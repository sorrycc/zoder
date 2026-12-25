//! Decides about one Bash command. The order of the steps is the design
//! (02 §5.8): what must never happen first, then questions, then grants.
//! Worker threads only, because it resolves paths.

const std = @import("std");
const builtin = @import("builtin");
const nfc = @import("../../base/unicode_nfc.zig");
const c = @import("../../runtime/contracts.zig");
const rules = @import("../rules.zig");
const paths = @import("../paths.zig");
const Snapshot = @import("../Snapshot.zig");
const parse = @import("parse.zig");
const analyze = @import("analyze.zig");
const readonly = @import("readonly.zig");
const danger = @import("danger.zig");
const removal = @import("removal.zig");
const Allocator = std.mem.Allocator;
const Word = analyze.Word;

const fold_unicode = builtin.os.tag.isDarwin();

pub const Input = struct {
    /// Tool name whose shell rules apply ("Bash" or "Monitor").
    tool: []const u8 = "Bash",
    command: []const u8,
    cwd: []const u8,
    /// False after `cd $X`: then relative paths can be anywhere.
    cwd_known: bool = true,
    s: *const Snapshot,
    w: c.Workspace,
    /// Directories of this session that may always be read.
    internal: []const []const u8,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cancel: *const c.Cancel,
};

fn deny(kind: @FieldType(c.Reason, "kind"), message: []const u8) c.Decision {
    return .{ .deny = .{ .kind = kind, .message = message } };
}

/// What holds even after an approval: sealed directories and deny rules.
pub fn denied(a: Allocator, in: Input, x: analyze.Analysis) Allocator.Error!?c.Decision {
    if (std.mem.trim(u8, in.command, " \t\r\n").len == 0) return deny(.other, "No command was provided, so it cannot be checked.");
    if (try sealedTarget(a, in, x)) |message| return deny(.safety_check, message);
    if (in.s.deny.len == 0) return null;
    if (try matching(a, in, x, .deny)) |r| return deny(.rule, try std.fmt.allocPrint(a, "Command denied by {s} rule: {s}", .{ r.source.wireName(), in.command }));
    for (x.commands) |*cmd| {
        const here = try withDirectory(a, in, x, cmd);
        for (cmd.redirects) |r| {
            if (!r.writes() or !r.target.literal()) continue;
            const facts = try resolve(a, here, r.target.value);
            if (try paths.writeDeny(a, in.s, in.w, facts)) |reason| return .{ .deny = reason };
        }
    }
    if (in.s.hasContentRule(.deny, "Read")) {
        const table = try readonly.parseTable(a);
        var targets: std.ArrayList([]const u8) = .empty;
        for (x.execs) |e| {
            var here = try withDirectory(a, in, x, e.command);
            var words = e.words;
            if (std.mem.eql(u8, e.name, "git")) {
                const at = danger.gitCommand(e);
                if (at > 1 and at < e.words.len) {
                    var i: usize = 1;
                    while (i < at) : (i += 1) {
                        const v = e.words[i].value;
                        if (std.mem.eql(u8, v, "-C") and i + 1 < at) {
                            i += 1;
                            try applyGitChdir(a, in.s.home, &here, e.words[i].value, e.words[i].literal());
                        } else if (std.mem.startsWith(u8, v, "-C") and v.len > 2) {
                            try applyGitChdir(a, in.s.home, &here, v[2..], e.words[i].literal());
                        } else if (analyze.oneOf(&.{ "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env" }, v) and i + 1 < at) {
                            i += 1;
                        }
                    }
                    var stripped: std.ArrayList(Word) = .empty;
                    try stripped.append(a, e.words[0]);
                    try stripped.appendSlice(a, e.words[at..]);
                    words = stripped.items;
                }
            }
            targets.clearRetainingCapacity();
            try readonly.readTargets(a, table, words, &targets);
            for (targets.items) |p| {
                const facts = try resolve(a, here, p);
                if (try paths.readDeny(a, in.s, in.w, facts)) |reason| return .{ .deny = reason };
            }
        }
    }
    return null;
}

fn applyGitChdir(a: Allocator, home: []const u8, here: *Input, dir: []const u8, is_literal: bool) Allocator.Error!void {
    if (!is_literal) {
        here.cwd_known = false;
        return;
    }
    if (dir.len > 0 and dir[0] == '~' and (dir.len == 1 or dir[1] == '/')) {
        here.cwd = try std.fs.path.resolve(a, &.{ home, std.mem.trimStart(u8, dir[1..], "/") });
        here.cwd_known = true;
    } else {
        here.cwd = try std.fs.path.resolve(a, &.{ here.cwd, dir });
        here.cwd_known = here.cwd_known or (dir.len > 0 and dir[0] == '/');
    }
}

pub const plan_bash_deny_text = "Plan mode is active: only read-only shell commands are allowed.";
pub const plan_git_program_deny_text = "Plan mode is active: this repository configures git to run external programs, which is not allowed in plan mode.";

/// Plan-mode Bash check: never honors Bash allow rules; only commands proven
/// read-only by `readonly.check` (with safe git config) may run.
pub fn checkPlan(a: Allocator, in: Input) Allocator.Error!c.Decision {
    const x = try analyze.analyze(a, in.command);
    if (try denied(a, in, x)) |d| return d;
    const v = try readonly.check(a, x) orelse return deny(.mode, plan_bash_deny_text);
    if (try matching(a, in, x, .ask)) |r|
        return .{ .ask = .{ .reason = .{ .kind = .rule, .message = try std.fmt.allocPrint(a, "A {s} rule requires confirmation: {s}", .{ r.source.wireName(), r.text }) } } };
    return readOnlyPlan(a, in, v);
}

/// Plan-mode recheck after an approval (for example reading outside cwd):
/// a command that is not read-only or reads a denied path is still denied.
pub fn planDenied(a: Allocator, in: Input, x: analyze.Analysis) Allocator.Error!?c.Decision {
    if (try denied(a, in, x)) |d| return d;
    const v = try readonly.check(a, x) orelse return deny(.mode, plan_bash_deny_text);
    for (v.reads) |p| if (try paths.readDeny(a, in.s, in.w, try resolve(a, in, p))) |r| return .{ .deny = r };
    if (v.uses_git and try readonly.gitRunsPrograms(a, in.io, in.env, in.cwd, in.cancel)) return deny(.mode, plan_git_program_deny_text);
    return null;
}

fn readOnlyPlan(a: Allocator, in: Input, v: readonly.Verdict) Allocator.Error!c.Decision {
    var question: ?c.Decision = null;
    for (v.reads) |p| switch (try paths.checkRead(a, in.s, in.w, in.internal, try resolve(a, in, p))) {
        .allow => {},
        .deny => |r| return .{ .deny = r },
        // Never fillable by a broad Bash allow rule in plan mode.
        .ask => |q| question = question orelse .{ .ask = .{ .reason = .{ .kind = .other, .message = q.reason.message }, .fillable = false } },
    };
    if (v.uses_git and try readonly.gitRunsPrograms(a, in.io, in.env, in.cwd, in.cancel)) return deny(.mode, plan_git_program_deny_text);
    if (question) |q| return q;
    return .{ .allow = .{} };
}

pub fn check(a: Allocator, in: Input) Allocator.Error!c.Decision {
    const x = try analyze.analyze(a, in.command);
    if (try denied(a, in, x)) |d| return d;

    if (try removal.check(a, x, .{ .io = in.io, .cwd = in.cwd, .home = in.s.home, .workspace = try std.mem.concat(a, []const u8, &.{ &.{in.w.root}, in.w.read_roots, in.w.write_roots, in.w.sealed }) })) |why|
        return .{ .ask = .{ .reason = .{ .kind = .safety_check, .message = why, .decision_point = "shell.dangerous_removal.ask" }, .bypass_immune = true } };
    if (x.incomplete) |why| if (removal.maybeUnparsedRemoval(in.command))
        return .{ .ask = .{ .reason = .{
            .kind = .safety_check,
            .message = try std.fmt.allocPrint(a, "This command mentions rm or rmdir and cannot be analyzed for dangerous removals, because {s}. This requires explicit approval and cannot be auto-allowed by permission rules.", .{why}),
            .decision_point = "shell.dangerous_removal.ask",
        }, .bypass_immune = true } };
    if (x.incomplete) |why| if (in.s.hasContentRule(.deny, in.tool) or in.s.hasContentRule(.ask, in.tool))
        return .{ .ask = .{ .reason = .{
            .kind = .safety_check,
            .message = try std.fmt.allocPrint(a, "This command cannot be compared with the deny and ask rules, because {s}.", .{why}),
        }, .bypass_immune = true } };
    if (try matching(a, in, x, .ask)) |r|
        return .{ .ask = .{ .reason = .{ .kind = .rule, .message = try std.fmt.allocPrint(a, "A {s} rule requires confirmation: {s}", .{ r.source.wireName(), r.text }) } } };

    const dangerous: ?c.Decision = if (danger.check(x) orelse if (x.incomplete != null) danger.checkUnparsed(in.command) else null) |warning| .{ .ask = .{ .reason = .{
        .kind = .safety_check,
        .message = try std.fmt.allocPrint(a, "This command {s}.", .{warning}),
    } } } else null;
    switch (try allowedBy(a, in.s, in.tool, x, in.command)) {
        // The rule names the redirections as well.
        .exact => return dangerous orelse .{ .allow = .{ .explicit = true } },
        .pattern => {
            if (dangerous) |d| return d;
            // The rule grants the program, not the files it is pointed at.
            const d = try redirections(a, in, x) orelse return .{ .allow = .{ .explicit = true } };
            return if (d == .ask and d.ask.fillable) .{ .allow = .{ .explicit = true } } else d;
        },
        .none => {},
    }
    if (try readonly.check(a, x)) |v| return readOnly(a, in, v);
    if (dangerous) |d| return d;
    if (try redirections(a, in, x)) |d| if (d == .deny or !d.ask.fillable) return d;
    if (x.incomplete != null and hasUnparsedWriteRedirect(in.command))
        return .{ .ask = .{
            .reason = .{
                .kind = .safety_check,
                .message = try std.fmt.allocPrint(a, "The file this command writes to cannot be determined: {s}", .{in.command}),
            },
        } };
    return bashAsk(a, in, x, null);
}

/// The ordinary question. `file` is what a redirection needs.
fn bashAsk(a: Allocator, in: Input, x: analyze.Analysis, file: ?c.Decision) Allocator.Error!c.Decision {
    if (file) |d| if (d == .deny or !d.ask.fillable) return d;
    return .{
        .ask = .{
            .reason = .{ .kind = .other, .message = try std.fmt.allocPrint(a, "Allow {s} to run: {s}?", .{ in.tool, in.command }) },
            // A tool-level allow covers unparsed syntax only when no
            // content rule or worktree seal could be bypassed.
            .fillable = x.incomplete == null or canFillIncomplete(in),
            .suggestions = try suggestions(a, in.tool, in.command, x),
        },
    };
}

fn canFillIncomplete(in: Input) bool {
    if (in.w.sealed.len > 0) return false;
    if (hasRestrictedContentRule(in.s, in.tool)) return false;
    return true;
}

/// Content rules that an unparsed command could bypass if a tool-level allow
/// filled the ask without full AST analysis.
fn hasRestrictedContentRule(s: *const Snapshot, tool: []const u8) bool {
    for (s.deny) |r| {
        if (r.content == null) continue;
        if (shellRuleMatches(r.tool, tool) or analyze.oneOf(&.{ "Read", "Edit", "Write" }, r.tool)) return true;
    }
    for (s.ask) |r| {
        if (r.content == null) continue;
        if (shellRuleMatches(r.tool, tool) or analyze.oneOf(&.{ "Edit", "Write" }, r.tool)) return true;
    }
    return false;
}

fn shellRuleMatches(rule_tool: []const u8, tool: []const u8) bool {
    return std.mem.eql(u8, rule_tool, tool) or std.mem.eql(u8, rule_tool, "*");
}

fn hasShellContentRule(s: *const Snapshot, behavior: c.RuleBehavior, tool: []const u8) bool {
    return s.hasContentRule(behavior, tool) or s.hasContentRule(behavior, "*");
}

/// Conservative scan for unquoted output redirections (`>`, `>>`, `>|`, `&>`,
/// `&>>`, `<>`, `>& file`, `>(...)`) in a command `parse.zig` could not finish.
/// Also checks command substitutions inside double quotes (`"$(...)"`, `` "`...`" ``).
/// Ignores fd duplications (`2>&1`, `>&-`), `/dev/null`, and plain arithmetic
/// (`$((a >> 1))`, `((a > b))`).
fn hasUnparsedWriteRedirect(cmd: []const u8) bool {
    return hasUnparsedWriteRedirectDepth(cmd, 0);
}

fn hasUnparsedWriteRedirectDepth(cmd: []const u8, depth: u8) bool {
    if (depth > 8) return true;
    var i: usize = 0;
    var in_single = false;
    var in_double = false;
    while (i < cmd.len) {
        const ch = cmd[i];
        if (in_single) {
            if (ch == '\'') in_single = false;
            i += 1;
            continue;
        }
        if (ch == '\\') {
            i += @min(2, cmd.len - i);
            continue;
        }
        if (ch == '"') {
            in_double = !in_double;
            i += 1;
            continue;
        }
        if (in_double) {
            if (ch == '$' and i + 1 < cmd.len and cmd[i + 1] == '(') {
                if (i + 2 < cmd.len and cmd[i + 2] == '(') {
                    if (skipPlainArithmetic(cmd, i + 3)) |after| {
                        i = after;
                        continue;
                    }
                }
                const end = matchingParen(cmd, i + 2) orelse return true;
                if (hasUnparsedWriteRedirectDepth(cmd[i + 2 .. end], depth + 1)) return true;
                i = end + 1;
                continue;
            }
            if (ch == '`') {
                const end = matchingBacktick(cmd, i + 1) orelse return true;
                if (hasUnparsedWriteRedirectDepth(cmd[i + 1 .. end], depth + 1)) return true;
                i = end + 1;
                continue;
            }
            i += 1;
            continue;
        }
        if (ch == '\'') {
            in_single = true;
            i += 1;
            continue;
        }
        if (ch == '#' and (i == 0 or std.mem.findScalar(u8, " \t\n;&|()", cmd[i - 1]) != null)) {
            while (i < cmd.len and cmd[i] != '\n') i += 1;
            continue;
        }
        // Skip plain arithmetic `$(( ... ))` and `(( ... ))` when they contain no
        // nested command substitution (`$(` or backtick), so `>` / `>>` arithmetic ops pass.
        if (ch == '$' and i + 2 < cmd.len and cmd[i + 1] == '(' and cmd[i + 2] == '(') {
            if (skipPlainArithmetic(cmd, i + 3)) |after| {
                i = after;
                continue;
            }
        }
        if (ch == '(' and i + 1 < cmd.len and cmd[i + 1] == '(' and (i == 0 or std.mem.findScalar(u8, " \t\n;&|()", cmd[i - 1]) != null)) {
            if (skipPlainArithmetic(cmd, i + 2)) |after| {
                i = after;
                continue;
            }
        }
        if (ch == '>') {
            if (i + 1 < cmd.len and cmd[i + 1] == '(') return true; // process substitution
            if (i + 1 < cmd.len and cmd[i + 1] == '&') {
                var k = i + 2;
                while (k < cmd.len and (cmd[k] == ' ' or cmd[k] == '\t')) k += 1;
                const fd_start = k;
                while (k < cmd.len and std.ascii.isDigit(cmd[k])) k += 1;
                if (k < cmd.len and cmd[k] == '-') k += 1;
                if (k > fd_start and (k == cmd.len or isRedirectDelim(cmd[k]))) {
                    i = k;
                    continue;
                }
                return true;
            }
            var k = i + 1;
            if (k < cmd.len and (cmd[k] == '>' or cmd[k] == '|')) k += 1;
            while (k < cmd.len and (cmd[k] == ' ' or cmd[k] == '\t')) k += 1;
            if (skipDevNull(cmd, k)) |after| {
                i = after;
                continue;
            }
            return true;
        }
        i += 1;
    }
    return false;
}

fn matchingParen(cmd: []const u8, start: usize) ?usize {
    var i = start;
    var depth: usize = 0;
    var in_single = false;
    var in_double = false;
    while (i < cmd.len) : (i += 1) {
        const ch = cmd[i];
        if (in_single) {
            if (ch == '\'') in_single = false;
            continue;
        }
        if (ch == '\\' and i + 1 < cmd.len) {
            i += 1;
            continue;
        }
        if (ch == '"') {
            in_double = !in_double;
            continue;
        }
        if (in_double) continue;
        if (ch == '\'') {
            in_single = true;
            continue;
        }
        if (ch == '(') {
            depth += 1;
        } else if (ch == ')') {
            if (depth == 0) return i;
            depth -= 1;
        }
    }
    return null;
}

fn matchingBacktick(cmd: []const u8, start: usize) ?usize {
    var i = start;
    while (i < cmd.len) : (i += 1) {
        if (cmd[i] == '\\' and i + 1 < cmd.len) {
            i += 1;
            continue;
        }
        if (cmd[i] == '`') return i;
    }
    return null;
}

fn isRedirectDelim(ch: u8) bool {
    return std.mem.findScalar(u8, " \t\r\n;&|()<>`}", ch) != null;
}

fn skipDevNull(cmd: []const u8, at: usize) ?usize {
    for ([_][]const u8{ "/dev/null", "'/dev/null'", "\"/dev/null\"" }) |lit| {
        if (std.mem.startsWith(u8, cmd[at..], lit)) {
            const end = at + lit.len;
            if (end == cmd.len or isRedirectDelim(cmd[end])) return end;
        }
    }
    return null;
}

fn skipPlainArithmetic(cmd: []const u8, body_start: usize) ?usize {
    var i = body_start;
    var depth: usize = 0;
    while (i < cmd.len) : (i += 1) {
        const ch = cmd[i];
        if (ch == '(') {
            depth += 1;
            continue;
        }
        if (ch == ')') {
            if (depth == 0) {
                if (i + 1 < cmd.len and cmd[i + 1] == ')') return i + 2;
                return null;
            }
            depth -= 1;
            continue;
        }
        if (ch == '$' and i + 1 < cmd.len and cmd[i + 1] == '(') return null;
        if (!isPlainArithChar(ch)) return null;
    }
    return null;
}

fn isPlainArithChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "_ \t\r+-*/%<>=!&|^~?:,$#.", ch) != null;
}

fn resolve(a: Allocator, in: Input, path: []const u8) Allocator.Error!paths.Facts {
    const full = if (path.len > 0 and path[0] == '~' and (path.len == 1 or path[1] == '/'))
        try std.mem.concat(a, u8, &.{ in.s.home, path[1..] })
    else
        try std.fs.path.resolve(a, &.{ in.cwd, path });
    return paths.resolve(a, in.io, full);
}

/// `in`, but in the directory where `cmd` runs.
fn withDirectory(a: Allocator, in: Input, x: analyze.Analysis, cmd: *const analyze.Simple) Allocator.Error!Input {
    const d = try analyze.directory(a, x, cmd, in.cwd, in.s.home);
    var out = in;
    out.cwd = d.path;
    out.cwd_known = d.known;
    return out;
}

/// The strictest decision about the files the command redirects into; null
/// when there are none.
fn redirections(a: Allocator, in: Input, x: analyze.Analysis) Allocator.Error!?c.Decision {
    var worst: ?c.Decision = null;
    for (x.commands) |*cmd| {
        const here = try withDirectory(a, in, x, cmd);
        for (cmd.redirects) |r| {
            if (!r.writes()) continue;
            if (r.target.static and std.mem.eql(u8, r.target.value, "/dev/null")) continue;
            const v = r.target.value;
            const rooted = v.len > 0 and (v[0] == '/' or v[0] == '~');
            const d: c.Decision = if (r.target.literal() and (here.cwd_known or rooted))
                try paths.checkWrite(a, in.s, in.w, try resolve(a, here, r.target.value))
            else
                .{ .ask = .{ .reason = .{ .kind = .safety_check, .message = try std.fmt.allocPrint(a, "The file this command writes to cannot be determined: {s}", .{r.target.raw}) } } };
            if (rank(d) > rank(worst orelse .{ .allow = .{} }) or worst == null) worst = d;
        }
    }
    return worst;
}

fn rank(d: c.Decision) u8 {
    return switch (d) {
        .allow => 0,
        .ask => |q| if (q.fillable) 1 else 2,
        .deny => 3,
    };
}

fn readOnly(a: Allocator, in: Input, v: readonly.Verdict) Allocator.Error!c.Decision {
    var question: ?c.Decision = null;
    for (v.reads) |p| switch (try paths.checkRead(a, in.s, in.w, in.internal, try resolve(a, in, p))) {
        .allow => {},
        .deny => |r| return .{ .deny = r },
        .ask => |q| question = question orelse .{ .ask = .{ .reason = .{ .kind = .other, .message = q.reason.message }, .fillable = q.reason.kind != .rule } },
    };
    if (question) |q| return q;
    if (v.uses_git and try readonly.gitRunsPrograms(a, in.io, in.env, in.cwd, in.cancel)) return .{ .ask = .{
        .reason = .{ .kind = .other, .message = "The configuration of this repository can make git run other programs." },
        .fillable = true,
    } };
    return .{ .allow = .{} };
}

// ---- rules ------------------------------------------------------------------

/// The first deny or ask rule that covers any part of the command. Looks
/// through assignments and wrappers as far as possible.
fn matching(a: Allocator, in: Input, x: analyze.Analysis, behavior: c.RuleBehavior) Allocator.Error!?rules.Rule {
    if (!hasShellContentRule(in.s, behavior, in.tool)) return null;
    var candidates: std.ArrayList([]const u8) = .empty;
    try candidates.append(a, std.mem.trim(u8, in.command, " \t\r\n"));
    for (x.base.segments) |seg| try candidates.append(a, seg.text);
    for (x.commands) |cmd| {
        try candidates.append(a, cmd.text);
        const end = analyze.head(cmd.words) orelse cmd.words.len;
        // Every place where a wrapper's options could end.
        for (0..@min(end + 1, cmd.words.len)) |i| {
            const text = try analyze.join(a, cmd.words[i..]);
            try candidates.append(a, text);
            const name = cmd.words[i].value;
            const base = analyze.baseName(name);
            if (base.len < name.len) try candidates.append(a, try std.mem.concat(a, u8, &.{ base, text[name.len..] }));
        }
    }
    for (x.execs) |e| try candidates.append(a, try analyze.join(a, e.words));
    for (in.s.list(behavior)) |r| {
        const pattern = r.content orelse continue;
        if (!shellRuleMatches(r.tool, in.tool)) continue;
        for (candidates.items) |text| if (try matchBashContent(a, pattern, text)) return r;
    }
    return null;
}

fn matchBashContent(a: Allocator, pattern: []const u8, value: []const u8) Allocator.Error!bool {
    if (!fold_unicode or (nfc.isAscii(pattern) and nfc.isAscii(value))) {
        return rules.matchContent(pattern, value, .{});
    }
    return rules.matchContent(try nfc.normalize(a, pattern), try nfc.normalize(a, value), .{});
}

/// Assignments that cannot change which program runs or what it does.
const safe_variables = [_][]const u8{ "NODE_ENV", "CI", "DEBUG", "VERBOSE", "LANG", "LC_ALL", "TZ", "TERM", "FORCE_COLOR", "NO_COLOR", "NPM_CONFIG_YES" };

const Grant = enum { none, pattern, exact };

fn allowedBy(a: Allocator, s: *const Snapshot, tool: []const u8, x: analyze.Analysis, command: []const u8) Allocator.Error!Grant {
    if (s.allow.len == 0) return .none;
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    for (s.allow) |r| {
        const pattern = r.content orelse continue;
        if (shellRuleMatches(r.tool, tool) and rules.kind(pattern) == .exact and try matchBashContent(a, pattern, trimmed)) return .exact;
    }
    if (x.incomplete != null or x.base.background or x.base.segments.len == 0 or x.base.hidden()) return .none;
    for (x.base.segments) |seg| {
        const cmd = x.base.commands[seg.command orelse return .none];
        if (!try segmentAllowed(a, s, tool, seg.text, cmd)) return .none;
    }
    return .pattern;
}

fn segmentAllowed(a: Allocator, s: *const Snapshot, tool: []const u8, text: []const u8, cmd: analyze.Simple) Allocator.Error!bool {
    for (cmd.assigns) |w| {
        const name = std.mem.trimEnd(u8, w.raw[0..std.mem.findScalar(u8, w.raw, '=').?], "+");
        if (!w.literal() or !analyze.oneOf(&safe_variables, name)) return false;
    }
    if (cmd.words.len == 0) return false;
    // An unknown program is never covered by the name in a rule.
    if (!cmd.words[0].literal()) return false;
    const stripped = safeWrappers(cmd.words);
    const inner = if (std.mem.eql(u8, cmd.words[stripped].value, "xargs")) xargsCommand(cmd.words, stripped) else null;
    for (s.allow) |r| {
        const pattern = r.content orelse continue;
        if (!shellRuleMatches(r.tool, tool)) continue;
        if (try matchBashContent(a, pattern, text)) return true;
        if (try matchBashContent(a, pattern, from(cmd, 0)) or try matchBashContent(a, pattern, from(cmd, stripped))) return true;
        // xargs only appends arguments, which such a rule allows anyway.
        if (inner) |i| if (rules.kind(pattern) != .exact and try matchBashContent(a, pattern, from(cmd, i))) return true;
    }
    return false;
}

/// The command as written, from word `i` on.
fn from(cmd: analyze.Simple, i: usize) []const u8 {
    const end = @intFromPtr(cmd.text.ptr) + cmd.text.len - @intFromPtr(cmd.source.ptr);
    return cmd.source[cmd.words[i].start..end];
}

/// Skips `timeout 5`, `nice -n 5`, `nohup` and similar when their options are
/// exactly known.
fn safeWrappers(words: []const Word) usize {
    var at: usize = 0;
    while (true) {
        const name = words[at].value;
        var i = at + 1;
        if (std.mem.eql(u8, name, "timeout")) {
            while (i < words.len and words[i].literal() and words[i].value.len > 1 and words[i].value[0] == '-') {
                const v = words[i].value;
                if (analyze.oneOf(&.{ "--foreground", "--preserve-status", "--verbose", "-v" }, v) or
                    std.mem.startsWith(u8, v, "--kill-after=") or std.mem.startsWith(u8, v, "--signal="))
                {
                    i += 1;
                } else if (analyze.oneOf(&.{ "-k", "-s", "--kill-after", "--signal" }, v)) {
                    i += 2;
                } else return at;
            }
            if (i >= words.len or !words[i].literal() or words[i].value.len == 0 or !std.ascii.isDigit(words[i].value[0])) return at;
            i += 1;
        } else if (std.mem.eql(u8, name, "nice")) {
            if (i + 1 < words.len and std.mem.eql(u8, words[i].value, "-n")) i += 2;
        } else if (std.mem.eql(u8, name, "stdbuf")) {
            const first = i;
            while (i < words.len and words[i].literal() and words[i].value.len > 2 and words[i].value[0] == '-' and std.mem.findScalar(u8, "ioe", words[i].value[1]) != null) i += 1;
            if (i == first) return at;
        } else if (!std.mem.eql(u8, name, "nohup")) return at;
        if (i < words.len and std.mem.eql(u8, words[i].value, "--")) i += 1;
        if (i >= words.len or !words[i].literal() or words[i].value.len == 0 or words[i].value[0] == '-') return at;
        at = i;
    }
}

fn xargsCommand(words: []const Word, at: usize) ?usize {
    var i = at + 1;
    while (i < words.len and words[i].literal() and words[i].value.len > 1 and words[i].value[0] == '-') {
        // An option whose value is a separate word would shift everything.
        if (words[i].value.len == 2 and std.mem.findScalar(u8, "0rtpx", words[i].value[1]) == null) return null;
        i += 1;
    }
    return if (i < words.len and words[i].literal()) i else null;
}

// ---- sealed directories -----------------------------------------------------

/// A write that leaves the worktree of the agent for the checkout it was made
/// from. Best effort: it finds literal targets only and is not a sandbox.
fn sealedTarget(a: Allocator, in: Input, x: analyze.Analysis) Allocator.Error!?[]const u8 {
    if (in.w.sealed.len == 0) return null;
    for (x.commands) |*cmd| {
        const here = try withDirectory(a, in, x, cmd);
        for (cmd.redirects) |r| if (r.writes()) if (try sealed(a, here, r.target)) |m| return m;
    }
    for (x.execs) |e| {
        const here = try withDirectory(a, in, x, e.command);
        const args = e.args();
        const Kind = enum { tee, touch, mkdir, rmdir, rm, unlink, truncate, chmod, chown, mv, cp, ln, install, rsync, sed, perl, dd, git };
        switch (std.meta.stringToEnum(Kind, e.name) orelse continue) {
            .tee, .touch, .mkdir, .rmdir, .rm, .unlink, .truncate, .chmod, .chown, .mv => for (args) |w| {
                if (try sealed(a, here, w)) |m| return m;
            },
            .cp, .ln, .install, .rsync => {
                if (args.len > 0) if (try sealed(a, here, args[args.len - 1])) |m| return m;
                for (args, 0..) |w, i| {
                    const v = w.value;
                    if (std.mem.startsWith(u8, v, "--target-directory=")) {
                        if (try sealedPath(a, here, v["--target-directory=".len..])) |m| return m;
                    } else if ((std.mem.eql(u8, v, "-t") or std.mem.eql(u8, v, "--target-directory")) and i + 1 < args.len) {
                        if (try sealed(a, here, args[i + 1])) |m| return m;
                    }
                }
            },
            .sed, .perl => {
                const in_place = for (args) |w| {
                    if (w.value.len > 1 and w.value[0] == '-' and (std.mem.startsWith(u8, w.value, "--in-place") or (w.value[1] != '-' and std.mem.findScalar(u8, w.value, 'i') != null))) break true;
                } else false;
                if (in_place) for (args) |w| if (try sealed(a, here, w)) |m| return m;
            },
            .dd => for (args) |w| if (std.mem.startsWith(u8, w.value, "of=")) if (try sealedPath(a, here, w.value[3..])) |m| return m,
            .git => if (try sealedGit(a, here, e)) |m| return m,
        }
    }
    return null;
}

fn sealed(a: Allocator, in: Input, w: Word) Allocator.Error!?[]const u8 {
    if (!w.static or w.value.len == 0 or w.value[0] == '-') return null;
    return sealedPath(a, in, w.value);
}

fn sealedPath(a: Allocator, in: Input, path: []const u8) Allocator.Error!?[]const u8 {
    const facts = try resolve(a, in, path);
    if (try paths.sealedReason(a, in.w, facts) == null) return null;
    return try std.fmt.allocPrint(a, "Command writes to {s}, which is in the main working tree. Use the matching path under {s}.", .{ facts.lexical, in.w.root });
}

fn sealedGit(a: Allocator, in: Input, e: analyze.Exec) Allocator.Error!?[]const u8 {
    const at = danger.gitCommand(e);
    if (at < e.words.len and analyze.oneOf(&.{ "diff", "log", "show", "status", "blame", "ls-files", "rev-parse", "describe", "shortlog", "merge-base", "rev-list", "cat-file" }, e.words[at].value)) return null;
    var elsewhere = false;
    for (e.words[1..@min(at, e.words.len)], 1..) |w, i| {
        if (std.mem.eql(u8, w.value, "-C")) elsewhere = true;
        const next: ?Word = if (i + 1 < e.words.len) e.words[i + 1] else null;
        if (analyze.oneOf(&.{ "-C", "--git-dir", "--work-tree" }, w.value)) {
            if (next) |n| if (try sealed(a, in, n)) |m| return m;
        }
        for ([_][]const u8{ "--git-dir=", "--work-tree=" }) |prefix| if (std.mem.startsWith(u8, w.value, prefix)) {
            if (try sealedPath(a, in, w.value[prefix.len..])) |m| return m;
        };
    }
    for (e.command.assigns) |w| for ([_][]const u8{ "GIT_DIR=", "GIT_WORK_TREE=" }) |prefix| if (w.static and std.mem.startsWith(u8, w.value, prefix)) {
        if (try sealedPath(a, in, w.value[prefix.len..])) |m| return m;
    };
    // After `cd` into the main working tree.
    return if (elsewhere) null else sealedPath(a, in, in.cwd);
}

// ---- suggestions ------------------------------------------------------------

const no_prefix = [_][]const u8{
    "sh",      "bash", "zsh",  "fish", "csh",    "tcsh",   "ksh",     "dash", "env",  "xargs", "nice", "stdbuf", "nohup",
    "timeout", "time", "sudo", "doas", "pkexec", "python", "python3", "node", "perl", "ruby",  "eval", "exec",
};

fn suggestions(a: Allocator, tool: []const u8, command: []const u8, x: analyze.Analysis) Allocator.Error![]const c.PermissionUpdate {
    if (std.mem.findAny(u8, command, "*\n") != null) return &.{};
    var content = command;
    if (!x.compound()) {
        const words = x.base.commands[0].words;
        if (words.len > 0 and words[0].literal() and !analyze.oneOf(&no_prefix, analyze.baseName(words[0].value))) {
            const two = words.len > 1 and words[1].literal() and subcommand(words[1].value);
            content = try std.fmt.allocPrint(a, "{s}{s}{s}:*", .{ words[0].value, if (two) " " else "", if (two) words[1].value else "" });
        }
    }
    const list = try a.alloc([]const u8, 1);
    list[0] = try std.fmt.allocPrint(a, "{s}({s})", .{ tool, content });
    const out = try a.alloc(c.PermissionUpdate, 1);
    out[0] = .{ .add_rules = .{ .rules = list, .behavior = .allow, .destination = .local } };
    return out;
}

fn subcommand(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isLower(s[0])) return false;
    for (s) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-') return false;
    return true;
}

test "shell_permission unparsed write redirect scan" {
    for ([_][]const u8{
        "if [[ -f a ]]; then echo hi > .git/hooks/pre-commit; fi",
        "if [[ -f a ]]; then echo hi >> out.txt; fi",
        "if [[ -f a ]]; then echo hi >| out.txt; fi",
        "if [[ -f a ]]; then echo hi &> out.txt; fi",
        "if [[ -f a ]]; then echo hi >& out.txt; fi",
        "if [[ -f a ]]; then echo hi > $OUT; fi",
        "if [[ -f a ]]; then echo hi | tee >(cat > out.txt); fi",
        "if [[ -f a ]]; then echo \"$(echo hi > out.txt)\"; fi",
        "if [[ -f a ]]; then echo \"`echo hi > out.txt`\"; fi",
        "echo $((echo hi > .git/hooks/pre-commit; echo '))'); echo ok)",
        "((echo hi > .git/hooks/pre-commit; echo '))'); echo ok)",
    }) |s| try std.testing.expect(hasUnparsedWriteRedirect(s));

    for ([_][]const u8{
        "if [[ -f a ]]; then echo yes; fi",
        "if [[ -f a ]]; then echo hi > /dev/null; fi",
        "if [[ -f a ]]; then echo hi >> '/dev/null' 2>&1; fi",
        "if [[ -f a ]]; then echo hi 2>&-; fi",
        "if [[ -f a ]]; then echo \"a > b\"; fi",
        "if [[ -f a ]]; then echo 'a > b'; fi",
        "if [[ -f a ]]; then echo `echo ok > /dev/null`; fi",
        "if [[ -f a ]]; then { echo ok > /dev/null;}; fi",
        "echo $((8 >> 1))",
        "echo \"$((2 > 1))\"",
        "if (( 2 > 1 )); then echo ok; fi",
        "if [[ -f a ]]; then echo ok # a > b\nfi",
    }) |s| try std.testing.expect(!hasUnparsedWriteRedirect(s));
}
