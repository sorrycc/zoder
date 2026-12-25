//! Stall detection for background Bash commands. Watches output file growth
//! and fires a one-shot statusless `<task-notification>` when output has been
//! stagnant for 45 seconds and the tail looks like an interactive prompt.
//! Follows QC `services/stallDetection.ts`.

const std = @import("std");
const util = @import("../../base/util.zig");
const c = @import("../../runtime/contracts.zig");
const Tasks = @import("../../runtime/tasks.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_check_interval_ms: u64 = 5_000;
pub const default_threshold_ms: u64 = 45_000;
pub const tail_bytes: usize = 1024;

pub const Options = struct {
    tasks: *Tasks,
    task_id: []const u8,
    tool_use_id: ?[]const u8 = null,
    owner_agent_id: ?[]const u8 = null,
    output_path: []const u8,
    description: []const u8,
    check_interval_ms: u64 = default_check_interval_ms,
    threshold_ms: u64 = default_threshold_ms,
};

/// Returns true if the last non-empty line of `tail` looks like an interactive
/// prompt waiting for keyboard input, matching QC `PROMPT_PATTERNS`.
pub fn looksLikePrompt(tail: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, tail, " \t\r\n\x0b\x0c");
    if (trimmed.len == 0) return false;
    const last_line = if (std.mem.findScalarLast(u8, trimmed, '\n')) |nl|
        trimmed[nl + 1 ..]
    else
        trimmed;
    if (last_line.len == 0) return false;

    if (containsIgnoreCase(last_line, "(y/n)")) return true;
    if (containsIgnoreCase(last_line, "[y/n]")) return true;
    if (containsIgnoreCase(last_line, "(yes/no)")) return true;
    if (containsIgnoreCase(last_line, "press any key")) return true;
    if (containsIgnoreCase(last_line, "press enter")) return true;
    if (containsIgnoreCase(last_line, "continue?")) return true;
    if (containsIgnoreCase(last_line, "overwrite?")) return true;

    // Directed question: `/\b(?:Do you|Would you|Shall I|Are you sure|Ready to)\b.*\? *$/i`
    const no_trailing_spaces = std.mem.trimEnd(u8, last_line, " ");
    if (no_trailing_spaces.len > 0 and no_trailing_spaces[no_trailing_spaces.len - 1] == '?') {
        const phrases = [_][]const u8{ "do you", "would you", "shall i", "are you sure", "ready to" };
        for (phrases) |phrase| {
            if (containsWordPhraseIgnoreCase(no_trailing_spaces, phrase)) return true;
        }
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn containsWordPhraseIgnoreCase(haystack: []const u8, phrase: []const u8) bool {
    if (phrase.len == 0 or phrase.len > haystack.len) return false;
    var pos: usize = 0;
    while (pos + phrase.len <= haystack.len) {
        const rel = std.ascii.findIgnoreCase(haystack[pos..], phrase) orelse return false;
        const start = pos + rel;
        const end = start + phrase.len;
        const left_ok = start == 0 or !isWordChar(haystack[start - 1]);
        const right_ok = end == haystack.len or !isWordChar(haystack[end]);
        if (left_ok and right_ok) return true;
        pos = start + 1;
    }
    return false;
}

/// Formats QC's exact statusless stall notification message.
pub fn formatNotification(
    a: Allocator,
    task_id: []const u8,
    tool_use_id: ?[]const u8,
    output_path: []const u8,
    description: []const u8,
    tail: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<task-notification>\n<task-id>");
    try appendXml(a, &out, task_id);
    try out.appendSlice(a, "</task-id>");
    if (tool_use_id) |id| if (id.len > 0) {
        try out.appendSlice(a, "\n<tool-use-id>");
        try appendXml(a, &out, id);
        try out.appendSlice(a, "</tool-use-id>");
    };
    if (output_path.len > 0) {
        try out.appendSlice(a, "\n<output-file>");
        try appendXml(a, &out, output_path);
        try out.appendSlice(a, "</output-file>");
    }
    try out.appendSlice(a, "\n<summary>Background command \"");
    try appendXml(a, &out, description);
    try out.appendSlice(a, "\" appears to be waiting for interactive input</summary>\n</task-notification>\nLast output:\n");
    try out.appendSlice(a, std.mem.trimEnd(u8, tail, " \t\r\n\x0b\x0c"));
    try out.appendSlice(a, "\n\nThe command is likely blocked on an interactive prompt. Stop this task and re-run with piped input (e.g., `echo y | command`) or a non-interactive flag if one exists.");
    return out.items;
}

fn appendXml(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    for (s) |ch| switch (ch) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        else => try out.append(a, ch),
    };
}

/// Self-owned watchdog that survives until its in-flight worker probe (if any)
/// finishes, even if `cancel()` is called while a probe is running.
pub const Watchdog = struct {
    rt: *c.Runtime,
    arena: std.heap.ArenaAllocator,
    tasks: *Tasks,
    task_id: []const u8,
    tool_use_id: ?[]const u8,
    owner_agent_id: ?[]const u8,
    output_path: []const u8,
    description: []const u8,
    check_interval_ms: u64,
    threshold_ms: u64,
    last_size: u64 = 0,
    last_growth_ms: i64,
    timer: ?c.Runtime.TimerId = null,
    in_flight: bool = false,
    fired: bool = false,
    cancelled: bool = false,
    // Set by the worker probe. `probe_tail` is freed at its full allocated
    // length; `probe_tail_len` tracks how many bytes were read into it.
    probe_size: ?u64 = null,
    probe_tail: ?[]u8 = null,
    probe_tail_len: usize = 0,

    pub fn start(rt: *c.Runtime, opts: Options) Allocator.Error!*Watchdog {
        const w = try rt.gpa.create(Watchdog);
        errdefer rt.gpa.destroy(w);
        var arena: std.heap.ArenaAllocator = .init(rt.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        w.* = .{
            .rt = rt,
            .arena = undefined,
            .tasks = opts.tasks,
            .task_id = try a.dupe(u8, opts.task_id),
            .tool_use_id = if (opts.tool_use_id) |id| try a.dupe(u8, id) else null,
            .owner_agent_id = if (opts.owner_agent_id) |id| try a.dupe(u8, id) else null,
            .output_path = try a.dupe(u8, opts.output_path),
            .description = try a.dupe(u8, opts.description),
            .check_interval_ms = @max(@as(u64, 1), opts.check_interval_ms),
            .threshold_ms = opts.threshold_ms,
            .last_growth_ms = util.monoMs(rt.io),
        };
        w.arena = arena;
        w.schedule();
        return w;
    }

    /// Cancels the watchdog. Frees it immediately unless a worker probe is in
    /// flight, in which case the completion callback frees it.
    pub fn cancel(w: *Watchdog) void {
        if (w.cancelled) return;
        w.cancelled = true;
        if (w.timer) |id| {
            w.rt.cancelTimer(id);
            w.timer = null;
        }
        if (!w.in_flight) w.destroy();
    }

    fn destroy(w: *Watchdog) void {
        if (w.probe_tail) |t| w.rt.gpa.free(t);
        const gpa = w.rt.gpa;
        w.arena.deinit();
        gpa.destroy(w);
    }

    fn schedule(w: *Watchdog) void {
        if (w.cancelled) return;
        w.timer = w.rt.after(w.check_interval_ms, .{ .ctx = w, .func = onTick }) catch null;
    }

    fn onTick(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const w: *Watchdog = @ptrCast(@alignCast(ctx.?));
        w.timer = null;
        if (w.cancelled) return;
        w.probe_size = null;
        if (w.probe_tail) |t| {
            rt.gpa.free(t);
            w.probe_tail = null;
            w.probe_tail_len = 0;
        }
        w.in_flight = true;
        rt.spawn(.{ .ctx = w, .func = onProbed }, probe, w) catch {
            w.in_flight = false;
            w.schedule();
        };
    }

    fn probe(_: Allocator, w: *Watchdog) c.Runtime.Result {
        const io = w.rt.io;
        const st = Io.Dir.cwd().statFile(io, w.output_path, .{}) catch return .{};
        w.probe_size = st.size;
        if (st.size != w.last_size) return .{};
        const now = util.monoMs(io);
        if (now - w.last_growth_ms < @as(i64, @intCast(w.threshold_ms))) return .{};
        if (st.size == 0) return .{};
        const file = Io.Dir.cwd().openFile(io, w.output_path, .{}) catch return .{};
        defer file.close(io);
        const from = st.size -| tail_bytes;
        const len: usize = @intCast(st.size - from);
        const buf = w.rt.gpa.alloc(u8, len) catch return .{};
        const n = file.readPositionalAll(io, buf, from) catch {
            w.rt.gpa.free(buf);
            return .{};
        };
        w.probe_tail = buf;
        w.probe_tail_len = n;
        return .{};
    }

    fn onProbed(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const w: *Watchdog = @ptrCast(@alignCast(ctx.?));
        if (w.cancelled) {
            w.in_flight = false;
            return w.destroy();
        }

        const now = util.monoMs(rt.io);
        const size = w.probe_size orelse {
            w.in_flight = false;
            w.schedule();
            return;
        };
        if (size != w.last_size) {
            w.last_size = size;
            w.last_growth_ms = now;
            w.in_flight = false;
            w.schedule();
            return;
        }
        if (now - w.last_growth_ms < @as(i64, @intCast(w.threshold_ms))) {
            w.in_flight = false;
            w.schedule();
            return;
        }
        const tail_buf = w.probe_tail orelse {
            w.last_growth_ms = now;
            w.in_flight = false;
            w.schedule();
            return;
        };
        const tail = tail_buf[0..w.probe_tail_len];
        if (!looksLikePrompt(tail)) {
            w.last_growth_ms = now;
            w.in_flight = false;
            w.schedule();
            return;
        }

        // Latch one-shot before delivering; keep `in_flight = true` across the
        // notification call so synchronous `cancel()` defers destruction safely.
        w.fired = true;
        var tmp: std.heap.ArenaAllocator = .init(rt.gpa);
        defer tmp.deinit();
        const decoded = std.fmt.allocPrint(tmp.allocator(), "{f}", .{std.unicode.fmtUtf8(tail)}) catch "";
        if (formatNotification(tmp.allocator(), w.task_id, w.tool_use_id, w.output_path, w.description, decoded)) |msg| {
            _ = w.tasks.emitBashStallNotification(w.owner_agent_id, msg);
        } else |_| {}
        w.in_flight = false;
        if (w.cancelled) w.destroy();
    }
};

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "shell stall: prompt pattern detection matches QC" {
    for ([_][]const u8{
        "Delete file? (y/n) ",
        "Continue? [Y/n]",
        "Proceed (yes/no)? ",
        "Do you want to continue? ",
        "Would you like to proceed?",
        "Shall I install dependencies?",
        "Are you sure you want to delete this?  ",
        "Ready to deploy?",
        "Press any key to continue...",
        "Press Enter to continue",
        "Continue?",
        "Overwrite? ",
        "line 1\nline 2\nProceed (Y/n)\n\n",
    }) |p| {
        try testing.expect(looksLikePrompt(p));
    }

    for ([_][]const u8{
        "",
        "   \n\n",
        "Compiling module 42/100...",
        "Question: did it work? Done.",
        "Do you want to continue?\nFinished building.",
        "undoyou want to proceed?",
    }) |non| {
        try testing.expect(!looksLikePrompt(non));
    }
}

test "shell stall: notification XML omits status tag and escapes fields" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const msg = try formatNotification(arena.allocator(), "b12345678", "call_1", "/tmp/a&b.output", "run <cmd>", "Continue? (y/n) \n");
    try testing.expect(std.mem.find(u8, msg, "<status>") == null);
    try testing.expectEqualStrings(
        "<task-notification>\n" ++
            "<task-id>b12345678</task-id>\n" ++
            "<tool-use-id>call_1</tool-use-id>\n" ++
            "<output-file>/tmp/a&amp;b.output</output-file>\n" ++
            "<summary>Background command \"run &lt;cmd&gt;\" appears to be waiting for interactive input</summary>\n" ++
            "</task-notification>\n" ++
            "Last output:\n" ++
            "Continue? (y/n)\n\n" ++
            "The command is likely blocked on an interactive prompt. Stop this task and re-run with piped input (e.g., `echo y | command`) or a non-interactive flag if one exists.",
        msg,
    );
}

test "shell stall: watchdog tracks file truncation and still fires on later prompt" {
    const Inbox = @import("../../runtime/inbox.zig");
    const io = testing.io;
    var env = try c.Runtime.Testing.init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const out_path = try std.fs.path.join(a, &.{ root, "out.log" });
    try tmp.dir.writeFile(io, .{ .sub_path = "out.log", .data = "startup banner line that is longer than the prompt" });

    var inbox: Inbox = .init(testing.allocator);
    defer inbox.deinit();
    const Ctx = struct {
        a: Allocator,
        fired: std.ArrayList([]const u8) = .empty,
        fn ignoreFrame(_: *anyopaque, _: *const c.Scope, _: c.Frame) void {}
        fn onNotify(ctx: *anyopaque, item: c.Item) error{ OutOfMemory, Full }!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            try s.fired.append(s.a, try s.a.dupe(u8, item.text));
        }
    };
    var ctx: Ctx = .{ .a = a };
    var tasks: Tasks = .{
        .rt = env.rt,
        .output = .{ .ptr = &ctx, .emit = Ctx.ignoreFrame },
        .inbox = &inbox,
        .main_input = .{ .ptr = &ctx, .push = Ctx.onNotify },
    };
    defer tasks.deinit();

    const w = try Watchdog.start(env.rt, .{
        .tasks = &tasks,
        .task_id = "b12345678",
        .output_path = out_path,
        .description = "trunc-test",
        .check_interval_ms = 15,
        .threshold_ms = 60,
    });
    defer w.cancel();

    // Let first tick observe the larger initial banner size.
    const t_banner = util.monoMs(io) + 500;
    while (w.last_size == 0 and util.monoMs(io) < t_banner) env.rt.pumpOnce();
    try testing.expect(w.last_size > 20);

    // Truncate to a shorter prompt; watchdog must notice the shrink and reset growth.
    try tmp.dir.writeFile(io, .{ .sub_path = "out.log", .data = "Continue? (y/n) " });
    const t_fire = util.monoMs(io) + 1500;
    while (ctx.fired.items.len == 0 and util.monoMs(io) < t_fire) env.rt.pumpOnce();
    try testing.expectEqual(@as(usize, 1), ctx.fired.items.len);
    try testing.expectEqual(@as(u64, "Continue? (y/n) ".len), w.last_size);
    try testing.expect(std.mem.find(u8, ctx.fired.items[0], "Continue? (y/n)") != null);
}
