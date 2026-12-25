//! Turns the body of a skill into the text for the model: fills in arguments
//! and variables, then runs the shell commands that are written into it.
//! Follows QC `utils/argumentSubstitution.ts`, `utils/promptShellExecution.ts`
//! and `skills/inlineSkillActivation.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Engine = @import("../permission/Engine.zig");
const bash = @import("../tools/bash.zig");
const Process = @import("../tools/shell/process.zig");
const Tasks = @import("../runtime/tasks.zig");
const Skill = @import("loader.zig").Skill;
const Catalog = @import("Catalog.zig");
const loop_skill = @import("loop.zig");
const workflow_builtins = @import("../workflow/builtins.zig");
const workflow_skills = @import("../workflow/skills.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const command_timeout_ms = 30_000;
/// Of one command. What is behind it is left out.
const max_output_bytes = 1 << 20;
const max_commands = 100;
const max_arguments = 10_000;
const disabled_text = "[shell command execution disabled by policy]";

pub const Host = struct {
    rt: *c.Runtime,
    /// Without one nothing may run.
    engine: ?*Engine,
    bash: *bash.Bash,
    /// `skills.disableShellExecution`
    no_shell: bool = false,
    /// Usually `.qoder`.
    config_dir_name: []const u8,
    /// The user configuration root.
    user_root: []const u8,
    /// Hard deadline passed to Monitor in dynamic `/loop` prompts.
    monitor_timeout_ms: u64 = 1_800_000,
    /// Session skill catalog, used to check `workflow-authoring` availability.
    catalog: ?*const Catalog = null,
    /// Session environment (for `QODER_SUBAGENT_MODEL` in `workflow-authoring`).
    env: ?*const std.process.Environ.Map = null,
};

/// The text is valid during the call.
pub const Rendered = union(enum) { ok: []const u8, failed: []const u8 };
/// Main thread, exactly once, never from inside `render`.
pub const Cont = struct { ctx: *anyopaque, func: *const fn (*anyopaque, *c.Runtime, Rendered) void };

/// Commands run where `scope` is, with what it may do and what the skill asks
/// for. Nobody is asked: what needs a question is refused. Visibility, hooks
/// and permissions of the skill itself are up to the caller. `cancel` must
/// live until the continuation.
pub fn render(h: *const Host, scope: *c.Scope, skill: *const Skill, args: ?[]const u8, cancel: *const c.Cancel, cont: Cont) Allocator.Error!void {
    const gpa = h.rt.gpa;
    const r = try gpa.create(Render);
    errdefer gpa.destroy(r);
    r.* = .{ .h = h, .scope = scope, .skill = skill, .arena = .init(gpa), .cancel = cancel, .cont = cont };
    errdefer r.arena.deinit();
    const a = r.arena.allocator();
    if (skill.dynamic) |kind| switch (kind) {
        .loop => switch (try loop_skill.render(a, h.rt.io, scope.cwd, h.config_dir_name, h.monitor_timeout_ms, args orelse "")) {
            .ok => |text| r.text = text,
            .failed => |why| r.failed = why,
        },
        .workflow_authoring => {
            r.text = if (h.env) |env|
                try workflow_builtins.stripForcedSubagentModel(a, workflow_builtins.authoring_reference, env)
            else
                workflow_builtins.authoring_reference;
        },
        .workflow => {
            const entry = &(skill.workflow.?);
            const authoring_avail = if (h.catalog) |cat|
                cat.isWorkflowAuthoringAvailable(scope.tools.contains("Skill"))
            else
                false;
            r.text = try workflow_skills.buildWorkflowCommandPrompt(a, entry, args orelse "", authoring_avail);
        },
    } else {
        r.text = try substitute(a, skill, args orelse "", .{ .session_id = scope.session_id, .config_dir_name = h.config_dir_name, .user_root = h.user_root });
        const found = try commands(a, r.text);
        if (h.no_shell and skill.source != .builtin) {
            const texts = try a.alloc([]const u8, found.len);
            @memset(texts, disabled_text);
            r.text = try replaced(a, r.text, found, texts);
        } else if (found.len > 0 and std.mem.eql(u8, skill.shell, "powershell")) {
            // Bash would make something else of them.
            r.failed = "The shell commands of this skill are written for PowerShell, which is not supported.";
        } else if (found.len > max_commands) {
            r.failed = "The skill has too many shell commands.";
        } else {
            r.commands = try a.alloc(Command, found.len);
            for (r.commands, found) |*x, p| x.* = .{ .r = r, .place = p, .call = undefined };
        }
    }
    scope.retain();
    r.open = 1;
    for (r.commands) |*x| {
        r.open += 1;
        x.begin();
    }
    h.rt.complete(.{ .ctx = r, .func = Render.start }, .{});
}

const Render = struct {
    h: *const Host,
    scope: *c.Scope,
    skill: *const Skill,
    arena: std.heap.ArenaAllocator,
    cancel: *const c.Cancel,
    cont: Cont,
    text: []const u8 = "",
    commands: []Command = &.{},
    open: usize = 0,
    /// The first problem; the others are stopped then.
    failed: ?[]const u8 = null,

    fn start(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        settled(@ptrCast(@alignCast(ctx.?)));
    }

    fn fail(r: *Render, x: *const Command, why: []const u8) void {
        if (r.failed != null) return;
        r.failed = std.fmt.allocPrint(r.arena.allocator(), "Shell command failed for pattern \"{s}\" in skill \"{s}\": {s}", .{ r.text[x.place.start..x.place.end], r.skill.name, why }) catch "Out of memory";
        for (r.commands) |*y| if (y.process) |p| p.stop(.stopped);
    }

    fn settled(r: *Render) void {
        r.open -= 1;
        if (r.open > 0) return;
        const rt = r.h.rt;
        const scope = r.scope;
        const answer: Rendered = if (r.cancel.requested()) .{ .failed = "Operation cancelled." } else if (r.failed) |why| .{ .failed = why } else if (r.finished()) |text| .{ .ok = text } else |_| .{ .failed = "Out of memory" };
        r.cont.func(r.cont.ctx, rt, answer);
        scope.release();
        r.arena.deinit();
        rt.gpa.destroy(r);
    }

    fn finished(r: *Render) Allocator.Error![]const u8 {
        const a = r.arena.allocator();
        const places = try a.alloc(Place, r.commands.len);
        const texts = try a.alloc([]const u8, r.commands.len);
        for (places, texts, r.commands) |*p, *t, x| {
            p.* = x.place;
            t.* = x.output;
        }
        return prompt(a, r.skill, if (texts.len > 0) try replaced(a, r.text, places, texts) else r.text);
    }
};

/// Tells the model where files of the skill are.
fn prompt(a: Allocator, skill: *const Skill, text: []const u8) Allocator.Error![]const u8 {
    return if (skill.source == .builtin or skill.dynamic == .workflow) text else std.fmt.allocPrint(a, "Base directory for this skill: {s}\n\n{s}", .{ skill.root, text });
}

const Command = struct {
    r: *Render,
    place: Place,
    call: c.ToolCall,
    overlay: c.QueryOverlay = .{},
    process: ?*Process = null,
    output_file: []const u8 = "",
    shell: []const u8 = "",
    output: []const u8 = "",

    fn begin(x: *Command) void {
        x.check() catch {
            x.r.fail(x, "Out of memory");
            // Not from inside `render`.
            x.r.h.rt.complete(.{ .ctx = x.r, .func = Render.start }, .{});
        };
    }

    fn check(x: *Command) Allocator.Error!void {
        const r = x.r;
        const a = r.arena.allocator();
        const engine = r.h.engine orelse {
            x.refuse();
            r.h.rt.complete(.{ .ctx = r, .func = Render.start }, .{});
            return;
        };
        x.call = .{
            .scope = r.scope,
            .id = try std.fmt.allocPrint(a, "skill:{s}:shell", .{r.skill.name}),
            .name = "Bash",
            .input = try json.object(a, .{ .command = x.place.command }),
            .message_uuid = @splat('0'),
            .arena = a,
            .cancel = r.cancel,
        };
        x.overlay.allowed_tools = r.skill.allowed_tools;
        const target: c.PermissionTarget = .{ .tool = "Bash", .kind = .{ .shell = .{ .command = x.place.command, .cwd = r.scope.cwd } } };
        engine.check(&x.call, target, .none, &x.overlay, .{ .ctx = x, .func = checked });
    }

    fn refuse(x: *Command) void {
        const why = std.fmt.allocPrint(x.r.arena.allocator(), "Shell command permission denied for skill \"{s}\": {s}", .{ x.r.skill.name, x.place.command }) catch "Out of memory";
        x.r.fail(x, why);
    }

    fn checked(ctx: *anyopaque, rt: *c.Runtime, d: *const c.Decision) void {
        const x: *Command = @ptrCast(@alignCast(ctx));
        const r = x.r;
        if (d.* != .allow) x.refuse();
        if (r.failed != null or r.cancel.requested()) return r.settled();
        rt.spawn(.{ .ctx = x, .func = prepared }, prepare, x) catch {
            r.fail(x, "Out of memory");
            r.settled();
        };
    }

    fn prepare(_: Allocator, x: *Command) c.Runtime.Result {
        x.shell = bash.findShell(x.r.arena.allocator(), x.r.h.rt.io, x.r.h.rt.env) catch return .{ .ok = false };
        return .{};
    }

    fn prepared(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const x: *Command = @ptrCast(@alignCast(ctx.?));
        const r = x.r;
        if (r.failed != null or r.cancel.requested()) return r.settled();
        x.launch() catch {
            r.fail(x, "Out of memory");
            r.settled();
        };
    }

    fn launch(x: *Command) Allocator.Error!void {
        const r = x.r;
        const a = r.arena.allocator();
        const b = r.h.bash;
        x.output_file = try std.fmt.allocPrint(a, "{s}/{s}.output", .{ try b.host.data.tasks(a, r.scope.session_id), Tasks.newShellId(r.h.rt.io) });
        const launch_env = try bash.launchEnv(b, a, r.scope);
        x.process = try Process.start(r.h.rt, .{
            .argv = &.{ x.shell, "-c", try bash.scriptFor(b, a, r.scope, x.shell, launch_env.host_path, launch_env.path, x.place.command, x.output_file, null) },
            .env = &launch_env.env,
            .cwd = r.scope.cwd,
            .output = x.output_file,
            .timeout_ms = command_timeout_ms,
            .cancel = r.cancel,
        }, false, .{ .ctx = x, .func = ended });
    }

    fn ended(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const x: *Command = @ptrCast(@alignCast(ctx.?));
        const r = x.r;
        const exit = x.process.?.exit;
        x.process.?.destroy();
        x.process = null;
        // Its exit code does not matter: the model sees what it printed.
        if (exit.failed) |why| r.fail(x, r.arena.allocator().dupe(u8, why) catch "Out of memory") else if (exit.why == .timeout) r.fail(x, "Command timed out after 30 seconds");
        rt.spawn(.{ .ctx = r, .func = Render.start }, collect, x) catch {
            r.fail(x, "Out of memory");
            r.settled();
        };
    }

    fn collect(_: Allocator, x: *Command) c.Runtime.Result {
        const io = x.r.h.rt.io;
        const a = x.r.arena.allocator();
        if (Io.Dir.cwd().openFile(io, x.output_file, .{})) |file| {
            defer file.close(io);
            const size = if (file.stat(io)) |st| @min(st.size, max_output_bytes) else |_| 0;
            if (a.alloc(u8, @intCast(size))) |buf| {
                const n = file.readPositionalAll(io, buf, 0) catch 0;
                x.output = util.trimSpace(util.cutUtf8(buf[0..n], n));
            } else |_| {}
        } else |_| {}
        Io.Dir.cwd().deleteFile(io, x.output_file) catch {};
        return .{};
    }
};

// ---- commands in the text ---------------------------------------------------

pub const Place = struct { start: usize, end: usize, command: []const u8 };

/// ` ```! ... ``` ` anywhere, and `` !`...` `` after a blank or at the start of
/// a line. In the order of the text.
pub fn commands(a: Allocator, text: []const u8) Allocator.Error![]const Place {
    var out: std.ArrayList(Place) = .empty;
    var i: usize = 0;
    while (std.mem.findAnyPos(u8, text, i, "`!")) |at| {
        i = at + 1;
        if (std.mem.startsWith(u8, text[at..], "```!")) {
            const close = std.mem.findPos(u8, text, at + 4, "```") orelse continue;
            i = close + 3;
            const command = util.trimSpace(text[at + 4 .. close]);
            if (command.len > 0) try out.append(a, .{ .start = at, .end = i, .command = command });
        } else if (std.mem.startsWith(u8, text[at..], "!`") and (at == 0 or std.ascii.isWhitespace(text[at - 1]))) {
            const close = std.mem.findScalarPos(u8, text, at + 2, '`') orelse continue;
            if (close == at + 2) continue;
            i = close + 1;
            const command = util.trimSpace(text[at + 2 .. close]);
            if (command.len > 0) try out.append(a, .{ .start = at, .end = i, .command = command });
        }
    }
    return out.items;
}

fn replaced(a: Allocator, text: []const u8, places: []const Place, texts: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (places, texts) |p, t| {
        try out.appendSlice(a, text[at..p.start]);
        try out.appendSlice(a, t);
        at = p.end;
    }
    try out.appendSlice(a, text[at..]);
    return out.items;
}

// ---- arguments and variables ------------------------------------------------

pub const Names = struct {
    session_id: []const u8,
    config_dir_name: []const u8,
    user_root: []const u8,
};

/// One pass: what is filled in is not looked at again.
pub fn substitute(a: Allocator, skill: *const Skill, args: []const u8, n: Names) Allocator.Error![]const u8 {
    const words = try split(a, args);
    const text = skill.body;
    var out: std.ArrayList(u8) = .empty;
    var used = false;
    var i: usize = 0;
    const user_dir = "~/${QODER_USER_CONFIG_DIR}";
    while (i < text.len) {
        const rest = text[i..];
        if (std.mem.startsWith(u8, rest, user_dir)) {
            try out.appendSlice(a, n.user_root);
            i += user_dir.len;
            continue;
        }
        if (text[i] != '$') {
            try out.append(a, text[i]);
            i += 1;
            continue;
        }
        if (variable(rest)) |name| {
            const len = name.len + 3;
            const table = [_][2][]const u8{
                .{ "QODER_SKILL_DIR", skill.root },
                .{ "QODER_SESSION_ID", n.session_id },
                .{ "QODER_CONFIG_DIR", n.config_dir_name },
                .{ "QODER_USER_CONFIG_DIR", n.config_dir_name },
            };
            try out.appendSlice(a, for (table) |row| {
                if (std.mem.eql(u8, row[0], name)) break row[1];
            } else rest[0..len]);
            i += len;
            continue;
        }
        const p = placeholder(rest[1..], skill.arguments) orelse {
            try out.append(a, '$');
            i += 1;
            continue;
        };
        i += 1 + p.len;
        if (p.index) |k| {
            if (k >= words.len) {
                try out.appendSlice(a, rest[0 .. 1 + p.len]);
                continue;
            }
            try out.appendSlice(a, words[k]);
        } else try out.appendSlice(a, args);
        used = true;
    }
    if (!used and args.len > 0) try out.print(a, "\n\nARGUMENTS: {s}", .{args});
    return out.items;
}

fn isWord(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn variable(s: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, s, "${")) return null;
    const end = std.mem.findScalar(u8, s, '}') orelse return null;
    const name = s[2..end];
    if (name.len == 0 or std.ascii.isDigit(name[0])) return null;
    for (name) |ch| if (!isWord(ch)) return null;
    return name;
}

/// What follows a `$`. `index` null: all arguments.
fn placeholder(s: []const u8, names: []const []const u8) ?struct { len: usize, index: ?usize } {
    var best: ?usize = null;
    for (names, 0..) |name, i| {
        if (name.len == 0 or !std.mem.startsWith(u8, s, name)) continue;
        if (s.len > name.len and (s[name.len] == '[' or isWord(s[name.len]))) continue;
        if (best == null or name.len > names[best.?].len) best = i;
    }
    if (best) |i| return .{ .len = names[i].len, .index = i };
    const all = "ARGUMENTS";
    if (std.mem.startsWith(u8, s, all)) {
        if (s.len > all.len and s[all.len] == '[') {
            const n = digits(s[all.len + 1 ..]);
            const end = all.len + 1 + n;
            if (n > 0 and end < s.len and s[end] == ']') return .{ .len = end + 1, .index = number(s[all.len + 1 ..][0..n]) };
        }
        return if (s.len == all.len or !isWord(s[all.len])) .{ .len = all.len, .index = null } else null;
    }
    const n = digits(s);
    if (n == 0 or (s.len > n and isWord(s[n]))) return null;
    return .{ .len = n, .index = number(s[0..n]) };
}

fn digits(s: []const u8) usize {
    var n: usize = 0;
    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
    return n;
}

fn number(s: []const u8) usize {
    return std.fmt.parseInt(usize, s, 10) catch std.math.maxInt(usize);
}

/// Words by the rules of a shell; operators only separate them, and so does a
/// quote without a partner, like the one in "don't".
fn split(a: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var open = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        ' ', '\t', '\r', '\n', '|', '&', ';', '(', ')', '<', '>' => {
            if (open) try out.append(a, try word.toOwnedSlice(a));
            open = false;
            if (out.items.len >= max_arguments) return out.items;
        },
        '#' => if (open) try word.append(a, '#') else break,
        '\'', '"' => |q| {
            if (!closed(text[i + 1 ..], q)) {
                if (open) try out.append(a, try word.toOwnedSlice(a));
                open = false;
                continue;
            }
            open = true;
            i += 1;
            while (i < text.len and text[i] != q) : (i += 1) {
                if (q == '"' and text[i] == '\\' and i + 1 < text.len and std.mem.findScalar(u8, "\"\\$`", text[i + 1]) != null) i += 1;
                try word.append(a, text[i]);
            }
        },
        '\\' => {
            open = true;
            i += 1;
            if (i < text.len) try word.append(a, text[i]);
        },
        else => |ch| {
            open = true;
            try word.append(a, ch);
        },
    };
    if (open) try out.append(a, word.items);
    return out.items;
}

/// Whether a string that starts here has an end.
fn closed(text: []const u8, quote: u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == quote) return true;
        if (quote == '"' and text[i] == '\\') i += 1;
    }
    return false;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn testSkill(body: []const u8) Skill {
    return .{ .name = "s", .description = "", .body = body, .location = "/k/s/SKILL.md", .root = "/k/s", .real_path = "", .source = .project };
}

test "skills body: arguments and variables" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n: Names = .{ .session_id = "sid", .config_dir_name = ".q", .user_root = "~/.q" };
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "$ARGUMENTS|$0|$ARGUMENTS[1]|$2|$9", "one 'two  three' $0", "one 'two  three' $0|one|two  three|$0|$9" },
        .{ "$version-$versions-$ver $version[0]", "1 2", "1-2-$ver $version[0]" },
        .{ "${QODER_SKILL_DIR}/x ${QODER_SESSION_ID} ${QODER_CONFIG_DIR} ~/${QODER_USER_CONFIG_DIR} ${QODER_USER_CONFIG_DIR} ${HOME} ${0}", "", "/k/s/x sid .q ~/.q .q ${HOME} ${0}" },
        .{ "nothing", "a b", "nothing\n\nARGUMENTS: a b" },
        .{ "cost: $5 $x $ARGUMENTSx $1a $", "a", "cost: $5 $x $ARGUMENTSx $1a $\n\nARGUMENTS: a" },
        .{ "[$ARGUMENTS]", "", "[]" },
    }) |x| {
        var s = testSkill(x[0]);
        s.arguments = &.{ "version", "versions" };
        try testing.expectEqualStrings(x[2], try substitute(a, &s, x[1], n));
    }
    const words = try split(a, "a\"b c\"d \"\" 'e\\' f\\ g && h > i # j");
    try testing.expectEqual(6, words.len);
    try testing.expectEqualStrings("ab cd||e\\|f g|h|i", try std.mem.join(a, "|", words));
    try testing.expectEqualStrings("don|t|touch|a b|x", try std.mem.join(a, "|", try split(a, "don't touch \"a b\" \"x")));
}

test "skills body: commands in the text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "!`one` x!`no` (!`no`)\n!`two\nlines`\n```!\nthree `x`\n```\n```sh\n!`four`\n``` !`` !`open";
    const found = try commands(a, text);
    try testing.expectEqual(4, found.len);
    try testing.expectEqualStrings("two\nlines", found[1].command);
    try testing.expectEqualStrings("three `x`", found[2].command);
    try testing.expectEqualStrings("[1] x!`no` (!`no`)\n[2]\n[3]\n```sh\n[4]\n``` !`` !`open", try replaced(a, text, found, &.{ "[1]", "[2]", "[3]", "[4]" }));
}

test "skills body: embedded shell commands honor shell prefix and fail closed" {
    const Scope = @import("../runtime/Scope.zig");
    const Inbox = @import("../runtime/inbox.zig");
    const io = testing.io;

    var env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    const log_file = try std.fs.path.join(a, &.{ root, "skill-prefix.log" });
    const wrapper = try std.fs.path.join(a, &.{ root, "skill-wrap" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "skill-wrap",
        .data = try std.fmt.allocPrint(a, "#!/bin/sh\nprintf 'SKILL_WRAPPED\\n' >> '{s}'\nexec /bin/sh -c \"$1\"\n", .{log_file}),
        .flags = .{ .permissions = .executable_file },
    });

    var inbox: Inbox = .init(testing.allocator);
    defer inbox.deinit();
    var view: c.ToolView = .{};
    const scope = try Scope.create(env.rt, .{ .session_id = "s-skill", .cwd = root, .tools = &view, .permission_mode = .bypass_permissions });
    defer scope.release();
    const engine = try Engine.init(env.rt, .{
        .settings = .{ .merged = json.emptyObject(), .layers = .initFill(json.emptyObject()), .warnings = &.{} },
        .home = root,
        .data = .{ .root = root, .project = try std.fmt.allocPrint(a, "{s}/projects/p", .{root}) },
        .config_dir_name = ".qoder",
        .mode = .bypass_permissions,
    });
    defer engine.deinit();
    var tasks: Tasks = .{ .rt = env.rt, .output = .{ .ptr = &view, .emit = struct {
        fn f(_: *anyopaque, _: *const c.Scope, _: c.Frame) void {}
    }.f }, .inbox = &inbox };
    defer tasks.deinit();
    var tool_host: @import("../tools/Host.zig") = .{
        .rt = env.rt,
        .data = .{ .root = root, .project = try std.fmt.allocPrint(a, "{s}/projects/p", .{root}) },
        .home = root,
        .config_dir_name = ".qoder",
        .engine = engine,
    };
    var bash_inst: bash.Bash = .{ .host = &tool_host, .tasks = &tasks };
    defer bash_inst.deinit();
    const host: Host = .{
        .rt = env.rt,
        .engine = engine,
        .bash = &bash_inst,
        .config_dir_name = ".qoder",
        .user_root = root,
    };

    const Sink = struct {
        done: bool = false,
        ok: []const u8 = "",
        failed: []const u8 = "",
        a: Allocator,
        fn on(ctx: *anyopaque, _: *c.Runtime, r: Rendered) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            switch (r) {
                .ok => |t| s.ok = s.a.dupe(u8, t) catch "",
                .failed => |t| s.failed = s.a.dupe(u8, t) catch "",
            }
            s.done = true;
        }
    };

    var cancel: c.Cancel = .{};
    try env.env.put("PATH", "/usr/bin:/bin");
    try env.env.put("QODER_SHELL_PREFIX", wrapper);
    var s1: Sink = .{ .a = a };
    const skill_ok = testSkill("val: !`echo hello`");
    try render(&host, scope, &skill_ok, null, &cancel, .{ .ctx = &s1, .func = Sink.on });
    env.rt.pumpUntil(&s1.done);
    try testing.expectEqualStrings("", s1.failed);
    try testing.expect(std.mem.endsWith(u8, s1.ok, "val: hello"));
    try testing.expectEqualStrings("SKILL_WRAPPED\n", util.readFile(a, io, log_file, 4096).?);

    // Missing prefix never runs the embedded command.
    const marker = try std.fs.path.join(a, &.{ root, "skill-escaped" });
    try env.env.put("QODER_SHELL_PREFIX", try std.fs.path.join(a, &.{ root, "missing-skill-wrap" }));
    var s2: Sink = .{ .a = a };
    const skill_esc = testSkill(try std.fmt.allocPrint(a, "val: !`touch '{s}' && echo RAN`", .{marker}));
    try render(&host, scope, &skill_esc, null, &cancel, .{ .ctx = &s2, .func = Sink.on });
    env.rt.pumpUntil(&s2.done);
    try testing.expect(!util.exists(io, marker));
    try testing.expect(std.mem.find(u8, s2.ok, "RAN") == null);

    // Embedded skill shell commands preserve process PATH (fake venv ahead of /usr/bin).
    _ = env.env.swapRemove("QODER_SHELL_PREFIX");
    try tmp.dir.createDirPath(io, "venv/bin");
    try tmp.dir.writeFile(io, .{
        .sub_path = "venv/bin/python3",
        .data = "#!/bin/sh\necho SKILL-VENV-PYTHON3\n",
        .flags = .{ .permissions = .executable_file },
    });
    const venv_bin = try std.fs.path.join(a, &.{ root, "venv/bin" });
    try env.env.put("PATH", try std.fmt.allocPrint(a, "{s}:/usr/bin:/bin", .{venv_bin}));
    var s3: Sink = .{ .a = a };
    const skill_venv = testSkill("py: !`python3`");
    try render(&host, scope, &skill_venv, null, &cancel, .{ .ctx = &s3, .func = Sink.on });
    env.rt.pumpUntil(&s3.done);
    try testing.expectEqualStrings("", s3.failed);
    try testing.expect(std.mem.endsWith(u8, s3.ok, "py: SKILL-VENV-PYTHON3"));
}

test "fuzz skills body" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const text = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var s = testSkill(text);
            s.arguments = &.{ "a", "ab" };
            const out = try substitute(a, &s, text[text.len / 2 ..], .{ .session_id = "s", .config_dir_name = ".q", .user_root = "~/.q" });
            var end: usize = 0;
            for (try commands(a, out)) |p| {
                try testing.expect(p.start >= end and p.end > p.start and p.command.len > 0);
                end = p.end;
            }
        }
    }.run, .{ .corpus = &.{"$ARGUMENTS[1] ${X} !`a` ```!\nb\n``` 'x\\"} });
}
