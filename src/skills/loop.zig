//! Bundled `/loop` skill: schedules a recurring prompt via CronCreate
//! (fixed-interval mode) or self-paced wakeups via ScheduleWakeup
//! (dynamic-pacing mode). Follows QC `skills/bundled/loop.ts` and
//! `skills/bundled/loop-md.ts`, adapted to omit unsupported durable persistence
//! and credit caps.

const std = @import("std");
const util = @import("../base/util.zig");
const loader = @import("loader.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const skill_name = "loop";
const default_max_age_days: u32 = 7;

pub const plain_print_refusal =
    "/loop requires a long-lived session (--input-format stream-json or an Agent SDK): plain -p mode exits as soon as the turn finishes, so scheduled timers cannot fire.";

pub const durable_refusal =
    "/loop does not support --durable, --permanent, or -p in headless qodercli because durable tasks across restarts are out of scope. Omit the flag for a session-only loop.";

pub const max_credits_refusal =
    "/loop does not support --max-credits because custom providers do not meter credits. Use --max-turns to cap the number of fires, or omit --max-credits.";

pub const usage_message =
    \\Usage: /loop [interval] <prompt>
    \\
    \\Run a prompt or slash command on a recurring interval, or let the agent
    \\self-pace with dynamic timing.
    \\
    \\## Modes
    \\
    \\**Fixed-interval** (explicit interval):
    \\  /loop 5m /babysit-prs
    \\  /loop 30m check the deploy
    \\  /loop check the deploy every 20m
    \\
    \\**Dynamic-pacing** (no interval — agent decides timing):
    \\  /loop monitor CI pipeline
    \\  /loop watch PR #123 for review
    \\
    \\In dynamic mode the agent uses ScheduleWakeup to decide when to
    \\wake up next (60s–3600s). Omitting the tool call ends the loop.
    \\
    \\## Intervals (fixed mode)
    \\
    \\Ns, Nm, Nh, Nd (e.g. 5m, 30m, 2h, 1d). Minimum granularity is 1 minute.
    \\If an explicit interval is provided, defaults to fixed-interval mode.
    \\
    \\## Examples
    \\
    \\  /loop 5m /babysit-prs         (fixed: every 5 min)
    \\  /loop 1h /standup 1           (fixed: every 1 hour)
    \\  /loop check the deploy        (dynamic: agent picks timing)
    \\  /loop monitor CI pipeline     (dynamic: agent picks timing)
    \\  /loop check deploy every 20m  (fixed: every 20 min)
;

const watch_renewal_guidance =
    "Keep the task ID from the start result. On later iterations, use its deadline and the expiry or closure notification to decide whether to re-arm. Start a replacement only if the watch ended and the task still needs events.";

pub fn builtinSkill() loader.Skill {
    return .{
        .name = skill_name,
        .description = "Run a prompt or slash command on a recurring interval (fixed mode) or with dynamic self-pacing (no interval). Examples: /loop 5m /foo, /loop monitor CI",
        .when_to_use = "When the user wants to set up a recurring task, poll for status, monitor something, or run something repeatedly. Supports fixed intervals (e.g. \"every 5 minutes\") and dynamic self-pacing (agent decides timing). Do NOT invoke for one-off tasks.",
        .argument_hint = "[interval] <prompt>",
        .user_invocable = true,
        .body = "",
        .location = skill_name,
        .root = "",
        .real_path = skill_name,
        .source = .builtin,
        .dynamic = .loop,
    };
}

pub const RenderResult = union(enum) {
    ok: []const u8,
    failed: []const u8,
};

pub const Mode = enum { fixed, dynamic };

pub const ParsedArgs = union(enum) {
    ok: struct {
        mode: Mode,
        interval: ?[]const u8 = null,
        prompt: []const u8,
        max_turns: ?[]const u8 = null,
    },
    rejected: []const u8,
};

/// Returns true if `<cwd>/<config_dir_name>/loop.md` exists and is a regular file.
pub fn hasLoopMd(a: Allocator, io: Io, cwd: []const u8, config_dir_name: []const u8) Allocator.Error!bool {
    if (cwd.len == 0) return false;
    const path = try std.fs.path.join(a, &.{ cwd, config_dir_name, "loop.md" });
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// Renders the `/loop` skill body for `args` in the active working directory `cwd`.
pub fn render(
    a: Allocator,
    io: Io,
    cwd: []const u8,
    config_dir_name: []const u8,
    monitor_timeout_ms: u64,
    args: []const u8,
) Allocator.Error!RenderResult {
    const trimmed = util.trimSpace(args);
    if (trimmed.len == 0) {
        if (try hasLoopMd(a, io, cwd, config_dir_name)) {
            return .{ .ok = try buildLoopMdPrompt(a, config_dir_name, monitor_timeout_ms) };
        }
        return .{ .ok = usage_message };
    }

    const parsed = switch (try parseArgs(a, trimmed)) {
        .rejected => |why| return .{ .failed = why },
        .ok => |ok| ok,
    };

    if (parsed.mode == .fixed) {
        if (util.trimSpace(parsed.prompt).len == 0) {
            return .{ .ok = usage_message };
        }
        return .{ .ok = try buildFixedPrompt(a, parsed.interval.?, parsed.prompt, parsed.max_turns) };
    }

    if (util.trimSpace(parsed.prompt).len == 0) {
        return .{ .ok = try buildAutonomousPrompt(a, parsed.max_turns) };
    }
    return .{ .ok = try buildDynamicPrompt(a, parsed.prompt, monitor_timeout_ms, parsed.max_turns) };
}

const TokenSpan = struct {
    start: usize,
    end: usize,
    idx: usize,
};

fn isAsciiSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

fn scanTokenSpans(a: Allocator, text: []const u8) Allocator.Error![]const TokenSpan {
    var out: std.ArrayList(TokenSpan) = .empty;
    var i: usize = 0;
    var idx: usize = 0;
    while (i < text.len) {
        while (i < text.len and isAsciiSpace(text[i])) : (i += 1) {}
        if (i >= text.len) break;
        const start = i;
        while (i < text.len and !isAsciiSpace(text[i])) : (i += 1) {}
        try out.append(a, .{ .start = start, .end = i, .idx = idx });
        idx += 1;
    }
    return out.items;
}

pub fn parseArgs(a: Allocator, raw: []const u8) Allocator.Error!ParsedArgs {
    const tokens = try scanTokenSpans(a, raw);

    var max_turns: ?[]const u8 = null;
    var kept: std.ArrayList(TokenSpan) = .empty;
    var removed_any = false;
    var i: usize = 0;
    while (i < tokens.len) : (i += 1) {
        const span = tokens[i];
        const tok = raw[span.start..span.end];
        if (std.mem.eql(u8, tok, "--durable") or std.mem.startsWith(u8, tok, "--durable=") or std.mem.eql(u8, tok, "--permanent") or std.mem.eql(u8, tok, "-p")) {
            return .{ .rejected = durable_refusal };
        }
        if (std.mem.eql(u8, tok, "--max-credits") or std.mem.startsWith(u8, tok, "--max-credits=")) {
            return .{ .rejected = max_credits_refusal };
        }
        if (std.mem.eql(u8, tok, "--max-turns")) {
            if (i + 1 < tokens.len) {
                const next = tokens[i + 1];
                const next_tok = raw[next.start..next.end];
                if (isAllDigits(next_tok)) {
                    if (max_turns == null) max_turns = stripLeadingZeros(next_tok);
                    removed_any = true;
                    i += 1;
                    continue;
                }
            }
        } else if (std.mem.startsWith(u8, tok, "--max-turns=")) {
            const val = tok["--max-turns=".len..];
            if (isAllDigits(val)) {
                if (max_turns == null) max_turns = stripLeadingZeros(val);
                removed_any = true;
                continue;
            }
        }
        try kept.append(a, span);
    }

    if (kept.items.len == 0) {
        return .{ .ok = .{ .mode = .dynamic, .prompt = "", .max_turns = max_turns } };
    }

    const cleaned: []const u8 = if (!removed_any)
        util.trimSpace(raw)
    else blk: {
        var out: std.ArrayList(u8) = .empty;
        for (kept.items, 0..) |cur, k| {
            if (k == 0) {
                try out.appendSlice(a, raw[cur.start..cur.end]);
                continue;
            }
            const prev = kept.items[k - 1];
            if (prev.idx + 1 == cur.idx) {
                try out.appendSlice(a, raw[prev.end..cur.end]);
            } else {
                const skipped = raw[prev.end..cur.start];
                const after_flag = raw[tokens[cur.idx - 1].end..cur.start];
                if (std.mem.findScalarLast(u8, after_flag, '\n')) |nl| {
                    try out.appendSlice(a, after_flag[nl..]);
                } else if (std.mem.findScalar(u8, skipped, '\n') != null) {
                    try out.append(a, '\n');
                } else {
                    try out.append(a, ' ');
                }
                try out.appendSlice(a, raw[cur.start..cur.end]);
            }
        }
        break :blk out.items;
    };

    const cleaned_spans = try scanTokenSpans(a, cleaned);
    if (cleaned_spans.len == 0) {
        return .{ .ok = .{ .mode = .dynamic, .prompt = "", .max_turns = max_turns } };
    }

    // Rule 1: leading token is an interval (`^\d+[smhd]$`).
    const first_tok = cleaned[cleaned_spans[0].start..cleaned_spans[0].end];
    if (isIntervalToken(first_tok)) {
        var rest_toks: std.ArrayList([]const u8) = .empty;
        for (cleaned_spans[1..]) |sp| try rest_toks.append(a, cleaned[sp.start..sp.end]);
        const prompt = try std.mem.join(a, " ", rest_toks.items);
        return .{ .ok = .{
            .mode = .fixed,
            .interval = first_tok,
            .prompt = prompt,
            .max_turns = max_turns,
        } };
    }

    // Rule 2: trailing `every <N><unit>` or `every <N> <unit-word>`.
    if (try matchTrailingEvery(a, cleaned, cleaned_spans)) |m| {
        return .{ .ok = .{
            .mode = .fixed,
            .interval = m.interval,
            .prompt = m.prompt,
            .max_turns = max_turns,
        } };
    }

    // Rule 3: dynamic-pacing mode (preserves line breaks, matching QC).
    return .{ .ok = .{
        .mode = .dynamic,
        .prompt = cleaned,
        .max_turns = max_turns,
    } };
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn stripLeadingZeros(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i + 1 < s.len and s[i] == '0') : (i += 1) {}
    return s[i..];
}

fn isIntervalToken(tok: []const u8) bool {
    if (tok.len < 2) return false;
    const unit = tok[tok.len - 1];
    if (unit != 's' and unit != 'm' and unit != 'h' and unit != 'd') return false;
    return isAllDigits(tok[0 .. tok.len - 1]);
}

fn normalizeUnit(raw: []const u8) ?u8 {
    if (raw.len == 1) {
        const ch = std.ascii.toLower(raw[0]);
        if (ch == 's' or ch == 'm' or ch == 'h' or ch == 'd') return ch;
        return null;
    }
    if (std.ascii.eqlIgnoreCase(raw, "second") or std.ascii.eqlIgnoreCase(raw, "seconds")) return 's';
    if (std.ascii.eqlIgnoreCase(raw, "minute") or std.ascii.eqlIgnoreCase(raw, "minutes")) return 'm';
    if (std.ascii.eqlIgnoreCase(raw, "hour") or std.ascii.eqlIgnoreCase(raw, "hours")) return 'h';
    if (std.ascii.eqlIgnoreCase(raw, "day") or std.ascii.eqlIgnoreCase(raw, "days")) return 'd';
    return null;
}

const TrailingMatch = struct { interval: []const u8, prompt: []const u8 };

fn matchTrailingEvery(a: Allocator, text: []const u8, spans: []const TokenSpan) Allocator.Error!?TrailingMatch {
    // Requires at least one prompt token before `every` (matching QC `\s+every\s+...`).
    // Form A: `<prompt...> every <N><unit>`
    if (spans.len >= 3) {
        const every_span = spans[spans.len - 2];
        const tail_span = spans[spans.len - 1];
        if (std.ascii.eqlIgnoreCase(text[every_span.start..every_span.end], "every")) {
            const tail = text[tail_span.start..tail_span.end];
            var digits_end: usize = 0;
            while (digits_end < tail.len and std.ascii.isDigit(tail[digits_end])) : (digits_end += 1) {}
            if (digits_end > 0 and digits_end < tail.len) {
                if (normalizeUnit(tail[digits_end..])) |unit| {
                    return .{
                        .interval = try std.fmt.allocPrint(a, "{s}{c}", .{ tail[0..digits_end], unit }),
                        .prompt = util.trimSpace(text[0..every_span.start]),
                    };
                }
            }
        }
    }
    // Form B: `<prompt...> every <N> <unit-word>`
    if (spans.len >= 4) {
        const every_span = spans[spans.len - 3];
        const n_span = spans[spans.len - 2];
        const unit_span = spans[spans.len - 1];
        if (std.ascii.eqlIgnoreCase(text[every_span.start..every_span.end], "every")) {
            const n = text[n_span.start..n_span.end];
            if (isAllDigits(n)) {
                if (normalizeUnit(text[unit_span.start..unit_span.end])) |unit| {
                    return .{
                        .interval = try std.fmt.allocPrint(a, "{s}{c}", .{ n, unit }),
                        .prompt = util.trimSpace(text[0..every_span.start]),
                    };
                }
            }
        }
    }
    return null;
}

fn budgetNotes(a: Allocator, max_turns: ?[]const u8) Allocator.Error![]const u8 {
    const mt = max_turns orelse return "";
    return std.fmt.allocPrint(
        a,
        "\n   - `maxTurns`: `{s}` (stop after {s} fires — the user asked for this, do not omit it)",
        .{ mt, mt },
    );
}

fn buildFixedPrompt(a: Allocator, interval: []const u8, prompt: []const u8, max_turns: ?[]const u8) Allocator.Error![]const u8 {
    const notes = try budgetNotes(a, max_turns);
    return std.fmt.allocPrint(
        a,
        "# /loop — schedule a recurring prompt (fixed-interval mode)\n\n" ++
            "Parse the input below into `[interval] <prompt…>` and schedule it with CronCreate.\n\n" ++
            "## Interval → cron\n\n" ++
            "The interval is: `{s}`\n" ++
            "The prompt is: `{s}`\n\n" ++
            "Supported suffixes: `s` (seconds, rounded up to nearest minute, min 1), `m` (minutes), `h` (hours), `d` (days). Convert:\n\n" ++
            "| Interval pattern      | Cron expression     | Notes                                    |\n" ++
            "|-----------------------|---------------------|------------------------------------------|\n" ++
            "| `Nm` where N ≤ 59   | `*/N * * * *`     | every N minutes                          |\n" ++
            "| `Nm` where N ≥ 60   | `0 */H * * *`     | round to hours (H = N/60, must divide 24)|\n" ++
            "| `Nh` where N ≤ 23   | `0 */N * * *`     | every N hours                            |\n" ++
            "| `Nd`                | `0 0 */N * *`     | every N days at midnight local           |\n" ++
            "| `Ns`                | treat as `ceil(N/60)m` | cron minimum granularity is 1 minute  |\n\n" ++
            "**If the interval doesn't cleanly divide its unit** (e.g. `7m` → `*/7 * * * *` gives uneven gaps at :56→:00; `90m` → 1.5h which cron can't express), pick the nearest clean interval and **MUST tell the user what you rounded to before calling CronCreate**. For seconds input specifically, **MUST inform the user** that their `Ns` interval was rounded up to `ceil(N/60)` minutes — the minimum granularity.\n\n" ++
            "## Action\n\n" ++
            "1. Call CronCreate with:\n" ++
            "   - `cron`: the expression from the table above\n" ++
            "   - `prompt`: `{s}` (verbatim; slash commands are passed through unchanged)\n" ++
            "   - `recurring`: `true`{s}\n" ++
            "2. Briefly confirm: what's scheduled, the cron expression, the human-readable cadence, that it's session-only (dies when process exits), auto-expires after {d} days, and that they can cancel sooner with CronDelete (include the job ID).\n" ++
            "3. **Then immediately execute the parsed prompt now** — don't wait for the first cron fire. If it's a slash command, invoke it via the Skill tool; otherwise act on it directly.",
        .{ interval, prompt, prompt, notes, default_max_age_days },
    );
}

fn buildDynamicPrompt(a: Allocator, prompt: []const u8, timeout_ms: u64, max_turns: ?[]const u8) Allocator.Error![]const u8 {
    const notes = try budgetNotes(a, max_turns);
    return std.fmt.allocPrint(
        a,
        "# /loop — dynamic-pacing mode\n\n" ++
            "You are entering a self-paced loop. You will execute the task, then decide when to check again using ScheduleWakeup.\n\n" ++
            "## Your task\n\n" ++
            "{s}\n\n" ++
            "## Dynamic-pacing rules\n\n" ++
            "Decide what makes the next iteration worth running — a passage of time, or an observable event.\n\n" ++
            "1. **Run the task now**, following the instructions above.\n" ++
            "2. **If the next run is gated on an event** (CI finishing, a log line matching, a file changing, a PR comment) and no Monitor is already running for it: arm one now with `timeout_ms: {d}`. Its events arrive as `<task-notification>` messages and wake this loop immediately — you do not wait for the ScheduleWakeup deadline. {s}\n" ++
            "3. **Briefly confirm**: that you're self-pacing, whether a Monitor is the primary wake signal, that you ran the task now, and what fallback delay you're about to pick. Write this as text *before* calling ScheduleWakeup — the turn ends as soon as that tool returns.\n" ++
            "4. **Then, as the last action of this turn, decide whether the loop continues.** If the task needs another iteration, call ScheduleWakeup with:\n" ++
            "   - `delaySeconds`: with a Monitor armed this is the **fallback heartbeat** — how long to wait if no event fires (lean 1200–1800s; idle ticks more frequent than the task needs are pure overhead). Without a Monitor this is the cadence — pick based on what you observed. Read the tool's own description for cache-aware delay guidance.\n" ++
            "   - `reason`: one short sentence on why you picked that delay.\n" ++
            "   - `prompt`: the literal text `{s}` — pass it verbatim so the next firing re-enters this skill and continues the loop.{s}\n" ++
            "   If it doesn't need another iteration, stop instead (step 6) — re-arming is a per-turn choice, not a default.\n" ++
            "5. **If you were woken by a `<task-notification>`** rather than this prompt: handle the event in the context of the loop task, then make the same decision. If the loop should continue, check whether the Monitor expired or ended (re-arm it as in step 2 if still needed) and call ScheduleWakeup again with the same `prompt` and the same 1200–1800s `delaySeconds` from step 4 (the Monitor remains the wake signal; the new wakeup is only the fallback heartbeat). If the event means the work is finished, stop (step 6).\n" ++
            "6. **To stop the loop** — the task is complete, further iterations can't make progress, or the user asked you to stop — call ScheduleWakeup with `stop: true` (no other fields) and TaskStop any Monitor you armed (use TaskList to find the task ID if it is no longer in context). Also CronDelete any CronCreate you armed (CronList to find it). Stopping is the loop's normal ending — the user can restart it anytime with /loop.\n\n" ++
            "## Two wake channels\n\n" ++
            "- **Monitor** = event-driven (\"wake me when something happens\")\n" ++
            "- **ScheduleWakeup** = time-driven fallback heartbeat (\"check in N seconds regardless\")\n" ++
            "- Use both together: the Monitor reacts instantly; the wakeup prevents hanging forever if the event never fires.\n\n" ++
            "## Important\n\n" ++
            "- Calling ScheduleWakeup = \"I want to continue monitoring\"\n" ++
            "- Calling ScheduleWakeup with `stop: true` = \"I'm done, end the loop\"\n" ++
            "- The delay is clamped to [60, 3600] seconds by the runtime",
        .{ prompt, timeout_ms, watch_renewal_guidance, prompt, notes },
    );
}

fn buildLoopMdPrompt(a: Allocator, config_dir_name: []const u8, timeout_ms: u64) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(
        a,
        "# /loop — loop.md task list mode (dynamic-pacing)\n\n" ++
            "The user has a `{s}/loop.md` file defining their loop task list. You are entering a self-paced loop driven by that file.\n\n" ++
            "## Action\n\n" ++
            "1. **Run the loop.md tasks now** — the sentinel `<<loop.md-dynamic>>` in the wakeup prompt will expand to the full file content at fire time.\n" ++
            "   If the next tick depends on an event and needs a watch, start Monitor with `timeout_ms: {d}`. {s}\n" ++
            "2. **After completing the tasks**, briefly confirm what you did.\n" ++
            "3. **Call ScheduleWakeup** with:\n" ++
            "   - `delaySeconds`: pick a sensible cadence based on the task nature — stay under 270s only if the tasks genuinely need that frequency, otherwise go 1200s+ (the context cache expires at 5 minutes, so the 300–1200s band pays a cache miss without earning it).\n" ++
            "   - `reason`: one sentence explaining your timing choice.\n" ++
            "   - `prompt`: the literal sentinel `<<loop.md-dynamic>>`\n" ++
            "4. **To stop the loop**, call ScheduleWakeup with `stop: true` and use TaskStop on any watch you armed.\n\n" ++
            "## Important\n\n" ++
            "- The `{s}/loop.md` content will be injected automatically on the first fire and whenever the file changes.\n" ++
            "- On subsequent unchanged fires, you'll get a reminder to continue the tasks from your cached context.\n" ++
            "- Calling ScheduleWakeup = continue; NOT calling = stop.",
        .{ config_dir_name, timeout_ms, watch_renewal_guidance, config_dir_name },
    );
}

fn buildAutonomousPrompt(a: Allocator, max_turns: ?[]const u8) Allocator.Error![]const u8 {
    const notes = try budgetNotes(a, max_turns);
    return std.fmt.allocPrint(
        a,
        "# /loop — autonomous-loop mode (dynamic-pacing)\n\n" ++
            "You are entering an autonomous self-paced loop with no specific user task. Perform a general project health check and maintenance cycle.\n\n" ++
            "## Autonomous-loop instructions (for the immediate execution and every fire)\n\n" ++
            "1. Check for any pending issues, failing tests, stale PRs, or deployment problems.\n" ++
            "2. Report findings briefly.\n" ++
            "3. Self-pace the next iteration via ScheduleWakeup.\n\n" ++
            "## Dynamic-pacing rules\n\n" ++
            "1. **Run the autonomous check now**.\n" ++
            "2. **Briefly confirm**: that this is the autonomous default in dynamic-pacing mode, that you ran the check now, and what fallback delay you're about to pick.\n" ++
            "3. **Call ScheduleWakeup** with:\n" ++
            "   - `delaySeconds`: 1800 (30 minutes) as a default autonomous cadence — idle checks rarely justify a tighter loop, and the context cache is already cold past 5 minutes.\n" ++
            "   - `reason`: explain what you found and why this delay is appropriate.\n" ++
            "   - `prompt`: the literal sentinel `<<autonomous-loop-dynamic>>`{s}\n" ++
            "4. **To stop the loop**, call ScheduleWakeup with `stop: true` (no other fields).",
        .{notes},
    );
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "loop skill: parseArgs covers fixed, trailing, dynamic, max-turns, and refused flags" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Leading interval -> fixed mode.
    const r1 = (try parseArgs(a, "5m check the deploy")).ok;
    try testing.expectEqual(Mode.fixed, r1.mode);
    try testing.expectEqualStrings("5m", r1.interval.?);
    try testing.expectEqualStrings("check the deploy", r1.prompt);
    try testing.expect(r1.max_turns == null);

    // Trailing "every <N><unit>" and "every <N> <unit-word>".
    const r2 = (try parseArgs(a, "check deploy every 20m")).ok;
    try testing.expectEqual(Mode.fixed, r2.mode);
    try testing.expectEqualStrings("20m", r2.interval.?);
    try testing.expectEqualStrings("check deploy", r2.prompt);

    const r3 = (try parseArgs(a, "watch build every 2 hours")).ok;
    try testing.expectEqual(Mode.fixed, r3.mode);
    try testing.expectEqualStrings("2h", r3.interval.?);
    try testing.expectEqualStrings("watch build", r3.prompt);

    // --max-turns stripped globally, first value wins.
    const r4 = (try parseArgs(a, "--max-turns 5 10m ping --max-turns=2")).ok;
    try testing.expectEqual(Mode.fixed, r4.mode);
    try testing.expectEqualStrings("10m", r4.interval.?);
    try testing.expectEqualStrings("ping", r4.prompt);
    try testing.expectEqualStrings("5", r4.max_turns.?);

    // Dynamic mode without interval.
    const r5 = (try parseArgs(a, "monitor CI pipeline --max-turns=3")).ok;
    try testing.expectEqual(Mode.dynamic, r5.mode);
    try testing.expect(r5.interval == null);
    try testing.expectEqualStrings("monitor CI pipeline", r5.prompt);
    try testing.expectEqualStrings("3", r5.max_turns.?);

    // Multi-line prompts keep line breaks in dynamic and trailing-every modes (matching QC).
    const ml_dyn = (try parseArgs(a, "Check these:\n- CI status\n- open PRs")).ok;
    try testing.expectEqual(Mode.dynamic, ml_dyn.mode);
    try testing.expectEqualStrings("Check these:\n- CI status\n- open PRs", ml_dyn.prompt);

    const ml_dyn_flag = (try parseArgs(a, "--max-turns 3\nCheck:\n- CI\n- PRs")).ok;
    try testing.expectEqual(Mode.dynamic, ml_dyn_flag.mode);
    try testing.expectEqualStrings("Check:\n- CI\n- PRs", ml_dyn_flag.prompt);
    try testing.expectEqualStrings("3", ml_dyn_flag.max_turns.?);

    const ml_dyn_mid = (try parseArgs(a, "monitor --max-turns 3 CI\n- step 1")).ok;
    try testing.expectEqual(Mode.dynamic, ml_dyn_mid.mode);
    try testing.expectEqualStrings("monitor CI\n- step 1", ml_dyn_mid.prompt);
    try testing.expectEqualStrings("3", ml_dyn_mid.max_turns.?);

    const ml_dyn_between = (try parseArgs(a, "- a\n--max-turns 3\n- b")).ok;
    try testing.expectEqual(Mode.dynamic, ml_dyn_between.mode);
    try testing.expectEqualStrings("- a\n- b", ml_dyn_between.prompt);
    try testing.expectEqualStrings("3", ml_dyn_between.max_turns.?);

    const ml_dyn_indented = (try parseArgs(a, "- a\n  --max-turns 3\n  - nested")).ok;
    try testing.expectEqual(Mode.dynamic, ml_dyn_indented.mode);
    try testing.expectEqualStrings("- a\n  - nested", ml_dyn_indented.prompt);
    try testing.expectEqualStrings("3", ml_dyn_indented.max_turns.?);

    const ml_dyn_two_flags = (try parseArgs(a, "line 1 --max-turns 3\n--max-turns 5 line 2")).ok;
    try testing.expectEqual(Mode.dynamic, ml_dyn_two_flags.mode);
    try testing.expectEqualStrings("line 1\nline 2", ml_dyn_two_flags.prompt);
    try testing.expectEqualStrings("3", ml_dyn_two_flags.max_turns.?);

    const ml_dyn_trail = (try parseArgs(a, "Check:\n- CI\n--max-turns=4")).ok;
    try testing.expectEqual(Mode.dynamic, ml_dyn_trail.mode);
    try testing.expectEqualStrings("Check:\n- CI", ml_dyn_trail.prompt);
    try testing.expectEqualStrings("4", ml_dyn_trail.max_turns.?);

    const ml_every = (try parseArgs(a, "Check:\n- deploy\n- logs every 10m")).ok;
    try testing.expectEqual(Mode.fixed, ml_every.mode);
    try testing.expectEqualStrings("10m", ml_every.interval.?);
    try testing.expectEqualStrings("Check:\n- deploy\n- logs", ml_every.prompt);

    // Leading-interval fixed mode flattens whitespace (matching QC).
    const ml_fixed = (try parseArgs(a, "5m Check:\n- a\n- b")).ok;
    try testing.expectEqual(Mode.fixed, ml_fixed.mode);
    try testing.expectEqualStrings("5m", ml_fixed.interval.?);
    try testing.expectEqualStrings("Check: - a - b", ml_fixed.prompt);

    // Unsupported durable and max-credits flags are refused cleanly.
    for ([_][]const u8{
        "--durable 5m check",
        "--durable 30d 5m check",
        "--durable=30d 5m check",
        "--permanent 5m check",
        "-p 5m check",
    }) |raw| {
        const res = try parseArgs(a, raw);
        try testing.expectEqualStrings(durable_refusal, res.rejected);
    }
    for ([_][]const u8{
        "--max-credits 10 5m check",
        "--max-credits=2.5 monitor CI",
    }) |raw| {
        const res = try parseArgs(a, raw);
        try testing.expectEqualStrings(max_credits_refusal, res.rejected);
    }
}

test "loop skill: render chooses usage, loop.md, fixed, dynamic, and autonomous prompts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    // Empty args without loop.md -> usage.
    const u = try render(a, io, root, ".qoder", 1_800_000, "");
    try testing.expectEqualStrings(usage_message, u.ok);

    // Leading interval with no prompt -> usage.
    const usage_interval_only = try render(a, io, root, ".qoder", 1_800_000, "5m");
    try testing.expectEqualStrings(usage_message, usage_interval_only.ok);

    // Only --max-turns -> autonomous mode carrying maxTurns.
    const auto_res = try render(a, io, root, ".qoder", 1_800_000, "--max-turns 4");
    try testing.expect(std.mem.find(u8, auto_res.ok, "<<autonomous-loop-dynamic>>") != null);
    try testing.expect(std.mem.find(u8, auto_res.ok, "`maxTurns`: `4`") != null);

    // Fixed mode omits durable and maxCredits.
    const fixed = try render(a, io, root, ".qoder", 1_800_000, "5m /check !`echo hi` $ARGUMENTS");
    try testing.expect(std.mem.find(u8, fixed.ok, "The interval is: `5m`") != null);
    try testing.expect(std.mem.find(u8, fixed.ok, "!`echo hi` $ARGUMENTS") != null);
    try testing.expect(std.mem.find(u8, fixed.ok, "durable") == null);
    try testing.expect(std.mem.find(u8, fixed.ok, "maxCredits") == null);

    // Dynamic mode includes timeout_ms and verbatim prompt.
    const dyn = try render(a, io, root, ".qoder", 1_800_000, "watch CI");
    try testing.expect(std.mem.find(u8, dyn.ok, "`timeout_ms: 1800000`") != null);
    try testing.expect(std.mem.find(u8, dyn.ok, "`watch CI`") != null);

    // Empty args with loop.md -> loop.md mode.
    try util.writeFile(io, try std.fs.path.join(a, &.{ root, ".qoder", "loop.md" }), "- check tests\n");
    const md = try render(a, io, root, ".qoder", 1_800_000, "");
    try testing.expect(std.mem.find(u8, md.ok, "<<loop.md-dynamic>>") != null);
    try testing.expect(std.mem.find(u8, md.ok, "`.qoder/loop.md`") != null);
}
