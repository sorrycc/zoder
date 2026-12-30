//! Command-line parsing. Names, defaults and messages follow QC
//! `cli/src/commands/index.ts`; what this version lacks fails explicitly.

const std = @import("std");
const settings = @import("../config/settings.zig");
const providers = @import("../config/providers.zig");
const retry = @import("../model/retry.zig");
const transport = @import("../model/transport.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const eql = std.mem.eql;

pub const OutputFormat = enum { text, json, @"stream-json" };
pub const InputFormat = enum { text, @"stream-json" };

/// For extensions and the SDK.
pub const DeferredArgs = struct {
    include_hook_events: bool = false,
    headless_fast_hooks: bool = false,
    disable_builtin_skills: bool = false,
    /// The only built-in skills to load; wins over the flag above.
    enable_builtin_skills: ?[]const []const u8 = null,
    strict_mcp_config: bool = false,
    /// "stdio" or the name of a tool that answers permission questions.
    permission_prompt_tool: ?[]const u8 = null,
    /// JSON or files, one per flag.
    mcp_config: []const []const u8 = &.{},
    /// The only servers that may run; null leaves it to the settings.
    allowed_mcp_server_names: ?[]const []const u8 = null,
};

pub const Args = struct {
    /// Positionals joined by one space, or `--prompt`.
    prompt: ?[]const u8 = null,
    print: bool = false,
    model: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    config_dir: ?[]const u8 = null,
    /// null: use the setting `output.format`.
    output_format: ?OutputFormat = null,
    input_format: InputFormat = .text,
    system_prompt: ?[]const u8 = null,
    system_prompt_file: ?[]const u8 = null,
    append_system_prompt: ?[]const u8 = null,
    append_system_prompt_file: ?[]const u8 = null,
    output_style: ?[]const u8 = null,
    settings: ?[]const u8 = null,
    setting_sources: ?[]const settings.Source = null,
    max_turns: ?u32 = null,
    /// Normalized retry count from `--max-model-request-retries` (0 disables retries).
    max_model_request_retries: ?u64 = null,
    overrides: providers.Overrides = .{},
    /// True when `--reasoning-effort ultracode` was passed on the command line.
    ultracode_requested: bool = false,
    /// True when an ordinary `--reasoning-effort` (other than `ultracode`) or
    /// `--thinking` / `--thinking-budget` was passed on the command line.
    has_explicit_ordinary_effort: bool = false,
    /// Canonical name of a mode, from the command line or the environment.
    permission_mode: ?[]const u8 = null,
    /// Entries of the tool lists, split; `tools` null means every tool.
    tools: ?[]const []const u8 = null,
    allowed_tools: []const []const u8 = &.{},
    disallowed_tools: []const []const u8 = &.{},
    add_dirs: []const []const u8 = &.{},
    attachments: []const []const u8 = &.{},
    session_id: ?[]const u8 = null,
    continue_latest: bool = false,
    /// "" when the flag had no value.
    resume_id: ?[]const u8 = null,
    /// Message UUID/id to truncate the resumed history through (`--resume-session-at`).
    resume_session_at: ?[]const u8 = null,
    /// Guard UUID ensuring `--resume-session-at` only drops the declared turn (`--resume-drops-turn`).
    resume_drops_turn: ?[]const u8 = null,
    fork_session: bool = false,
    /// "" when `--worktree` was passed with no name.
    worktree: ?[]const u8 = null,
    list_sessions: bool = false,
    list_models: bool = false,
    /// Trimmed display name from `-n`/`--name`; null if omitted or blank.
    name: ?[]const u8 = null,
    /// Identifier from `--delete-session` ("" when passed as empty string).
    delete_session: ?[]const u8 = null,
    no_session_persistence: bool = false,
    include_partial_messages: bool = false,
    replay_user_messages: bool = false,
    forward_subagent_text: bool = false,
    /// The type of agent that the main conversation is.
    agent: ?[]const u8 = null,
    /// JSON with definitions of agents.
    agents: ?[]const u8 = null,
    fake_responses: ?[]const u8 = null,
    proxy: ?[]const u8 = null,
    debug: bool = false,
    /// Accepted flags that have no effect, listed for `--debug`.
    ignored: []const []const u8 = &.{},
    deferred: DeferredArgs = .{},
};

pub const McpAction = enum { login, logout, status };
/// `argv` is everything after the action, unparsed.
pub const McpCommand = struct { action: McpAction, argv: []const []const u8 };

pub const ParseResult = union(enum) {
    ok: Args,
    mcp: McpCommand,
    version,
    help,
    fail: []const u8, // text for stderr; the exit code is always 1
};

const Arity = enum { flag, value, optional, variadic };
const Id = enum {
    // zig fmt: off
    print, prompt, model, cwd, workspace, config_dir, output_format, output_format_alias, input_format,
    system_prompt, system_prompt_file, append_system_prompt, append_system_prompt_file, output_style, settings,
    setting_sources, max_turns, max_model_request_retries, max_output_tokens, reasoning_effort, thinking, thinking_budget,
    context_window, list_models, session_id, include_partial_messages, replay_user_messages, forward_subagent_text, fake_responses,
    proxy, debug, version, help, permission_mode, bypass, tools, allowed_tools, disallowed_tools,
    add_dir, attachment, include_hook_events, headless_fast_hooks, disable_builtin_skills, enable_builtin_skills, strict_mcp_config,
    permission_prompt_tool, mcp_config, allowed_mcp_server_names,
    no_session_persistence, continue_latest, resume_session, resume_session_at, resume_drops_turn, fork_session, worktree, list_sessions, name, delete_session, agent, agents,
    ignored, later, unsupported,
    // zig fmt: on
};
const Option = struct { long: []const u8 = "", short: u8 = 0, arity: Arity = .flag, id: Id };

const options = [_]Option{
    .{ .long = "print", .short = 'p', .id = .print },
    .{ .long = "prompt", .arity = .value, .id = .prompt },
    .{ .long = "model", .short = 'm', .arity = .value, .id = .model },
    .{ .long = "cwd", .short = 'w', .arity = .value, .id = .cwd },
    .{ .long = "workspace", .arity = .value, .id = .workspace },
    .{ .long = "config-dir", .arity = .value, .id = .config_dir },
    .{ .long = "output-format", .short = 'o', .arity = .value, .id = .output_format },
    .{ .short = 'f', .arity = .value, .id = .output_format_alias },
    .{ .long = "input-format", .arity = .value, .id = .input_format },
    .{ .long = "system-prompt", .arity = .value, .id = .system_prompt },
    .{ .long = "system-prompt-file", .arity = .value, .id = .system_prompt_file },
    .{ .long = "append-system-prompt", .arity = .value, .id = .append_system_prompt },
    .{ .long = "append-system-prompt-file", .arity = .value, .id = .append_system_prompt_file },
    .{ .long = "output-style", .arity = .value, .id = .output_style },
    .{ .long = "settings", .arity = .value, .id = .settings },
    .{ .long = "setting-sources", .arity = .value, .id = .setting_sources },
    .{ .long = "max-turns", .arity = .value, .id = .max_turns },
    .{ .long = "max-model-request-retries", .arity = .value, .id = .max_model_request_retries },
    .{ .long = "max-output-tokens", .arity = .value, .id = .max_output_tokens },
    .{ .long = "reasoning-effort", .arity = .value, .id = .reasoning_effort },
    .{ .long = "thinking", .arity = .value, .id = .thinking },
    .{ .long = "thinking-budget", .arity = .value, .id = .thinking_budget },
    .{ .long = "context-window", .arity = .value, .id = .context_window },
    .{ .long = "list-models", .id = .list_models },
    .{ .long = "session-id", .arity = .value, .id = .session_id },
    .{ .long = "include-partial-messages", .id = .include_partial_messages },
    .{ .long = "replay-user-messages", .id = .replay_user_messages },
    .{ .long = "forward-subagent-text", .id = .forward_subagent_text },
    .{ .long = "fake-responses", .arity = .value, .id = .fake_responses },
    .{ .long = "proxy", .arity = .value, .id = .proxy },
    .{ .long = "debug", .short = 'd', .id = .debug },
    .{ .long = "version", .short = 'v', .id = .version },
    .{ .long = "help", .short = 'h', .id = .help },
    // Permissions and sessions.
    .{ .long = "continue", .short = 'c', .id = .continue_latest },
    .{ .long = "resume", .short = 'r', .arity = .optional, .id = .resume_session },
    .{ .long = "fork-session", .id = .fork_session },
    .{ .long = "list-sessions", .id = .list_sessions },
    .{ .long = "name", .short = 'n', .arity = .value, .id = .name },
    .{ .long = "delete-session", .arity = .value, .id = .delete_session },
    .{ .long = "no-session-persistence", .id = .no_session_persistence },
    .{ .long = "permission-mode", .arity = .value, .id = .permission_mode },
    .{ .long = "dangerously-skip-permissions", .id = .bypass },
    .{ .long = "yolo", .id = .bypass },
    .{ .long = "tools", .arity = .variadic, .id = .tools },
    .{ .long = "allowed-tools", .arity = .value, .id = .allowed_tools },
    .{ .long = "disallowed-tools", .arity = .value, .id = .disallowed_tools },
    .{ .long = "add-dir", .arity = .value, .id = .add_dir },
    .{ .long = "include-hook-events", .id = .include_hook_events },
    .{ .long = "headless-fast-hooks", .id = .headless_fast_hooks },
    .{ .long = "disable-builtin-skills", .id = .disable_builtin_skills },
    .{ .long = "enable-builtin-skills", .arity = .value, .id = .enable_builtin_skills },
    .{ .long = "strict-mcp-config", .id = .strict_mcp_config },
    // The SDK control protocol.
    .{ .long = "permission-prompt-tool", .arity = .value, .id = .permission_prompt_tool },
    .{ .long = "mcp-config", .arity = .value, .id = .mcp_config },
    // Servers inside the SDK are not limited by it.
    .{ .long = "allowed-mcp-server-names", .arity = .value, .id = .allowed_mcp_server_names },
    .{ .long = "agent", .arity = .value, .id = .agent },
    .{ .long = "agents", .arity = .value, .id = .agents },
    .{ .long = "resume-session-at", .arity = .value, .id = .resume_session_at },
    .{ .long = "resume-drops-turn", .arity = .value, .id = .resume_drops_turn },
    // No effect without a terminal UI.
    .{ .long = "quiet", .short = 'q', .id = .ignored },
    .{ .long = "screen-reader", .id = .ignored },
    .{ .long = "alternate-buffer", .id = .ignored },
    .{ .long = "raw-output", .id = .ignored },
    .{ .long = "accept-raw-output-risk", .id = .ignored },
    .{ .long = "allow-plugin-mcp", .id = .ignored },
    .{ .long = "emit-reference-content", .id = .ignored },
    // Out of scope.
    .{ .long = "prompt-interactive", .short = 'i', .arity = .value, .id = .unsupported },
    .{ .long = "acp", .id = .unsupported },
    .{ .long = "sdk", .id = .unsupported },
    .{ .long = "bare", .id = .unsupported },
    .{ .long = "worktree", .arity = .optional, .id = .worktree },
    .{ .long = "attachment", .arity = .value, .id = .attachment },
    .{ .long = "plugin-dir", .arity = .value, .id = .unsupported },
    .{ .long = "session-mirror", .id = .unsupported },
    .{ .long = "extensions", .short = 'e', .arity = .value, .id = .unsupported },
    .{ .long = "list-extensions", .short = 'l', .id = .unsupported },
    .{ .long = "record-responses", .arity = .value, .id = .unsupported },
    .{ .long = "messaging-socket-path", .arity = .value, .id = .unsupported },
    .{ .long = "remote", .arity = .optional, .id = .unsupported },
    .{ .long = "remote-session", .arity = .value, .id = .unsupported },
};

fn findLong(name: []const u8) ?*const Option {
    for (&options) |*o| if (o.long.len > 0 and eql(u8, o.long, name)) return o;
    return null;
}

fn findShort(c: u8) ?*const Option {
    for (&options) |*o| if (o.short == c) return o;
    return null;
}

pub fn parse(arena: Allocator, argv: []const []const u8, env: *const Environ.Map) Allocator.Error!ParseResult {
    if (argv.len > 0 and eql(u8, argv[0], "mcp")) return parseMcp(arena, argv[1..]);
    var p: Parser = .{ .arena = arena };
    p.run(argv) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Stop => return p.stop.?,
    };
    return p.finish(env) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Stop => p.stop.?,
    };
}

fn parseMcp(arena: Allocator, rest: []const []const u8) Allocator.Error!ParseResult {
    if (rest.len > 0) if (std.meta.stringToEnum(McpAction, rest[0])) |action| {
        return .{ .mcp = .{ .action = action, .argv = rest[1..] } };
    };
    const space = if (rest.len > 0) " " else "";
    const word = if (rest.len > 0) rest[0] else "";
    return .{ .fail = try std.fmt.allocPrint(arena, "Error: unsupported subcommand \"mcp{s}{s}\". Supported: login, logout, status.", .{ space, word }) };
}

const Parser = struct {
    arena: Allocator,
    out: Args = .{},
    stop: ?ParseResult = null,
    positionals: std.ArrayList([]const u8) = .empty,
    prompt_flag: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    format: ?[]const u8 = null,
    format_alias: ?[]const u8 = null,
    input_format: ?[]const u8 = null,
    permission_mode: ?[]const u8 = null,
    bypass: bool = false,
    sources: std.ArrayList([]const u8) = .empty,
    tools: std.ArrayList([]const u8) = .empty,
    allowed: std.ArrayList([]const u8) = .empty,
    disallowed: std.ArrayList([]const u8) = .empty,
    add_dirs: std.ArrayList([]const u8) = .empty,
    attachments: std.ArrayList([]const u8) = .empty,
    mcp_names: std.ArrayList([]const u8) = .empty,
    builtin_skills: std.ArrayList([]const u8) = .empty,
    mcp_config: std.ArrayList([]const u8) = .empty,
    ignored: std.ArrayList([]const u8) = .empty,
    max_output_tokens: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
    thinking_budget: ?[]const u8 = null,
    context_window: ?[]const u8 = null,
    max_model_request_retries: ?[]const u8 = null,
    later: ?[]const u8 = null,
    unsupported: ?[]const u8 = null,

    const Error = error{ OutOfMemory, Stop };

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        p.stop = .{ .fail = try std.fmt.allocPrint(p.arena, fmt, args) };
        return error.Stop;
    }

    fn run(p: *Parser, argv: []const []const u8) Error!void {
        var i: usize = 0;
        while (i < argv.len) {
            const arg = argv[i];
            i += 1;
            if (eql(u8, arg, "--")) {
                try p.positionals.appendSlice(p.arena, argv[i..]);
                return;
            }
            if (std.mem.startsWith(u8, arg, "--")) {
                const eq = std.mem.findScalar(u8, arg, '=');
                const name = arg[2 .. eq orelse arg.len];
                const opt = findLong(name) orelse {
                    // Reported after parsing, like QC, so --version still wins.
                    try p.positionals.append(p.arena, arg);
                    continue;
                };
                if (eq != null) {
                    // A flag takes no value: `--yolo=false` must not turn it on.
                    if (opt.arity == .flag) try p.positionals.append(p.arena, arg) else try p.apply(opt, arg[eq.? + 1 ..]);
                } else i += try p.take(opt, argv[i..]);
            } else if (arg.len > 1 and arg[0] == '-') {
                i += try p.shorts(arg, argv[i..]);
            } else try p.positionals.append(p.arena, arg);
        }
    }

    /// Handles `-x`, `-xVALUE` and clusters such as `-pd`.
    fn shorts(p: *Parser, arg: []const u8, rest: []const []const u8) Error!usize {
        if (findShort(arg[1]) == null) {
            try p.positionals.append(p.arena, arg);
            return 0;
        }
        for (arg[1..], 1..) |c, at| {
            const opt = findShort(c) orelse return p.fail("error: unknown option '-{c}'", .{c});
            const last = at + 1 == arg.len;
            if (last) return p.take(opt, rest);
            if (opt.arity == .flag) {
                try p.apply(opt, "");
            } else {
                try p.apply(opt, arg[at + 1 ..]);
                return 0;
            }
        }
        return 0;
    }

    /// Consumes the values of `opt` from `rest`; returns how many.
    fn take(p: *Parser, opt: *const Option, rest: []const []const u8) Error!usize {
        switch (opt.arity) {
            .flag => try p.apply(opt, ""),
            .value => {
                if (rest.len == 0) return p.fail("error: option '{s}' argument missing", .{try p.display(opt)});
                try p.apply(opt, rest[0]);
                return 1;
            },
            .optional => {
                const has = rest.len > 0 and !std.mem.startsWith(u8, rest[0], "-");
                try p.apply(opt, if (has) rest[0] else "");
                return @intFromBool(has);
            },
            .variadic => {
                var n: usize = 0;
                while (n < rest.len and !std.mem.startsWith(u8, rest[n], "-")) : (n += 1) try p.apply(opt, rest[n]);
                if (n == 0) return p.fail("error: option '{s}' argument missing", .{try p.display(opt)});
                return n;
            },
        }
        return 0;
    }

    fn display(p: *Parser, opt: *const Option) Allocator.Error![]const u8 {
        if (opt.long.len == 0) return std.fmt.allocPrint(p.arena, "-{c}", .{opt.short});
        return std.fmt.allocPrint(p.arena, "--{s}", .{opt.long});
    }

    fn apply(p: *Parser, opt: *const Option, v: []const u8) Error!void {
        const o = &p.out;
        switch (opt.id) {
            .print => o.print = true,
            .prompt => p.prompt_flag = v,
            .model => o.model = v,
            .cwd => o.cwd = v,
            .workspace => p.workspace = v,
            .config_dir => o.config_dir = v,
            .output_format => p.format = v,
            .output_format_alias => p.format_alias = v,
            .input_format => p.input_format = v,
            .system_prompt => o.system_prompt = v,
            .system_prompt_file => o.system_prompt_file = v,
            .append_system_prompt => o.append_system_prompt = v,
            .append_system_prompt_file => o.append_system_prompt_file = v,
            .output_style => o.output_style = v,
            .settings => o.settings = v,
            .setting_sources => try p.sources.append(p.arena, v),
            .max_turns => {
                const digits = util.trimSpace(v);
                const n = if (allDigits(digits)) std.fmt.parseInt(u32, digits, 10) catch null else null;
                o.max_turns = n orelse return p.fail("error: option '--max-turns <count>' argument '{s}' is invalid. --max-turns must be a non-negative integer (0 disables the limit)", .{v});
            },
            .max_model_request_retries => p.max_model_request_retries = v,
            .max_output_tokens => p.max_output_tokens = v,
            .reasoning_effort => p.effort = v,
            .thinking => p.thinking = v,
            .thinking_budget => p.thinking_budget = v,
            .context_window => p.context_window = v,
            .list_models => o.list_models = true,
            .session_id => o.session_id = v,
            .include_partial_messages => o.include_partial_messages = true,
            .replay_user_messages => o.replay_user_messages = true,
            .forward_subagent_text => o.forward_subagent_text = true,
            .agent => o.agent = v,
            .agents => o.agents = v,
            .fake_responses => o.fake_responses = v,
            .proxy => o.proxy = v,
            .debug => o.debug = true,
            .version, .help => {
                p.stop = if (opt.id == .version) .version else .help;
                return error.Stop;
            },
            .permission_mode => p.permission_mode = v,
            .bypass => p.bypass = true,
            .tools => {
                o.tools = &.{}; // an empty list means no tools
                try splitTools(p.arena, &p.tools, v);
            },
            .allowed_tools => try splitTools(p.arena, &p.allowed, v),
            .disallowed_tools => try splitTools(p.arena, &p.disallowed, v),
            .add_dir => try p.commaSeparated(&p.add_dirs, v),
            .attachment => try p.attachments.append(p.arena, v),
            .include_hook_events => o.deferred.include_hook_events = true,
            .headless_fast_hooks => o.deferred.headless_fast_hooks = true,
            .disable_builtin_skills => o.deferred.disable_builtin_skills = true,
            .enable_builtin_skills => {
                try p.commaSeparated(&p.builtin_skills, v);
                o.deferred.enable_builtin_skills = p.builtin_skills.items;
            },
            .strict_mcp_config => o.deferred.strict_mcp_config = true,
            .permission_prompt_tool => o.deferred.permission_prompt_tool = if (v.len > 0) v else null,
            .mcp_config => try p.mcp_config.append(p.arena, v),
            .allowed_mcp_server_names => {
                try p.commaSeparated(&p.mcp_names, v);
                o.deferred.allowed_mcp_server_names = p.mcp_names.items;
            },
            .no_session_persistence => o.no_session_persistence = true,
            .continue_latest => o.continue_latest = true,
            .resume_session => o.resume_id = v,
            .resume_session_at => o.resume_session_at = v,
            .resume_drops_turn => o.resume_drops_turn = v,
            .fork_session => o.fork_session = true,
            .worktree => o.worktree = v,
            .list_sessions => o.list_sessions = true,
            .name => {
                const trimmed = util.trimSpace(v);
                o.name = if (trimmed.len > 0) trimmed else null;
            },
            .delete_session => o.delete_session = v,
            .ignored => try p.ignored.append(p.arena, try p.display(opt)),
            .later => if (p.later == null) {
                p.later = try p.display(opt);
            },
            .unsupported => if (p.unsupported == null) {
                p.unsupported = try p.display(opt);
            },
        }
    }

    fn commaSeparated(p: *Parser, list: *std.ArrayList([]const u8), v: []const u8) Allocator.Error!void {
        var it = std.mem.splitScalar(u8, v, ',');
        while (it.next()) |part| {
            const s = util.trimSpace(part);
            if (s.len > 0) try list.append(p.arena, s);
        }
    }

    fn finish(p: *Parser, env: *const Environ.Map) Error!ParseResult {
        const o = &p.out;
        for (p.positionals.items) |arg| {
            if (std.mem.startsWith(u8, arg, "--") and arg.len > 2)
                return p.fail("error: unknown option '{s}'", .{arg[0 .. std.mem.findScalar(u8, arg, '=') orelse arg.len]});
        }
        if (p.format orelse p.format_alias) |f| o.output_format = std.meta.stringToEnum(OutputFormat, f) orelse
            return p.fail("Invalid values:\n  Argument: output-format, Given: \"{s}\", Choices: \"text\", \"json\", \"stream-json\"", .{f});
        if (p.input_format) |f| o.input_format = std.meta.stringToEnum(InputFormat, f) orelse
            return p.fail("Invalid values:\n  Argument: input-format, Given: \"{s}\", Choices: \"text\", \"stream-json\"", .{f});

        if (p.permission_mode orelse envValue(env, "QODER_PERMISSION_MODE")) |raw| {
            o.permission_mode = permissionMode(raw) orelse
                return p.fail("Invalid values:\n  Argument: permission-mode, Given: \"{s}\", Choices: \"default\", \"plan\", \"auto\", \"bypass_permissions\", \"accept_edits\", \"dont_ask\"", .{raw});
        }
        if (p.bypass) o.permission_mode = "bypass_permissions";
        if (o.continue_latest and o.resume_id != null)
            return p.fail("Cannot combine --continue, --resume, --remote, and --remote-session.", .{});

        const positional: ?[]const u8 = if (p.positionals.items.len > 0) try std.mem.join(p.arena, " ", p.positionals.items) else null;
        const flag: ?[]const u8 = if (p.prompt_flag) |s| (if (s.len > 0) s else null) else null;
        if (flag != null and positional != null)
            return p.fail("Cannot use both a positional prompt and the --prompt flag together", .{});
        o.prompt = flag orelse positional;

        if (p.unsupported) |name| return p.fail("Error: {s} is not supported by zoder.", .{name});
        if (p.later) |name| return p.fail("Error: {s} is not supported yet by zoder.", .{name});
        if (o.permission_mode) |m| if (eql(u8, m, "auto"))
            return p.fail("Permission mode \"{s}\" is not supported by zoder", .{m});
        if (!o.print and p.prompt_flag == null and o.input_format != .@"stream-json" and !o.list_sessions and !o.list_models and o.delete_session == null)
            return p.fail("zoder only supports non-interactive mode. Use -p/--print.", .{});

        try p.modelOverrides();
        if (o.proxy) |raw| {
            if (transport.validateProxy("--proxy", raw, true)) |problem| {
                return p.fail("Error: {s}", .{try problem.formatMessage(p.arena)});
            }
            o.proxy = util.trimSpace(raw);
        }
        if (p.max_model_request_retries) |raw| o.max_model_request_retries = retry.parseRetries(raw) orelse
            return p.fail("Error: Invalid max model request retries: {s}. Must be a finite number.", .{raw});
        if (o.cwd == null) o.cwd = p.workspace orelse envValue(env, "QODER_WORKING_DIR");
        if (o.model == null) o.model = envValue(env, "QODER_MODEL");
        if (o.session_id == null) o.session_id = envValue(env, "QODER_SESSION_ID");
        if (o.append_system_prompt == null) o.append_system_prompt = envValue(env, "QODER_APPEND_SYSTEM_PROMPT");

        if (p.sources.items.len > 0) {
            var sources: std.ArrayList(settings.Source) = .empty;
            for (p.sources.items) |v| {
                var it = std.mem.splitScalar(u8, v, ',');
                while (it.next()) |s| if (std.meta.stringToEnum(settings.Source, util.trimSpace(s))) |x| try sources.append(p.arena, x);
            }
            o.setting_sources = sources.items;
        }
        o.deferred.mcp_config = p.mcp_config.items;
        if (o.tools != null) o.tools = p.tools.items;
        o.allowed_tools = p.allowed.items;
        o.disallowed_tools = p.disallowed.items;
        o.add_dirs = p.add_dirs.items;
        o.attachments = p.attachments.items;
        o.ignored = p.ignored.items;
        return .{ .ok = o.* };
    }

    fn modelOverrides(p: *Parser) Error!void {
        const ov = &p.out.overrides;
        const prefs = &ov.preferences;
        // QC knows only these two sizes and ignores anything else.
        if (p.max_output_tokens) |s| {
            if (eql(u8, s, "16k")) prefs.max_output_tokens = 16 * 1024;
            if (eql(u8, s, "32k")) prefs.max_output_tokens = 32 * 1024;
        }
        if (p.context_window) |s| prefs.context_window = positiveInt(s) orelse
            return p.fail("Error: Invalid context window: {s}. Must be a positive integer.", .{s});
        if (p.effort) |raw| {
            const s = util.trimSpace(raw);
            if (std.ascii.eqlIgnoreCase(s, "auto")) {
                ov.reset_effort = true;
                p.out.has_explicit_ordinary_effort = true;
            } else if (std.ascii.eqlIgnoreCase(s, "ultracode")) {
                prefs.effort = .xhigh;
                p.out.ultracode_requested = true;
            } else {
                prefs.effort = providers.parseEffort(s) orelse
                    return p.fail("Error: Invalid reasoning effort: {s}. Valid values are: auto, none, low, medium, high, xhigh, max, ultracode.", .{raw});
                p.out.has_explicit_ordinary_effort = true;
            }
        }
        const budget: ?u32 = if (p.thinking_budget) |s| positiveInt(s) orelse
            return p.fail("Error: Invalid thinking budget: {s}. Must be a positive integer.", .{s}) else null;
        if (budget != null) p.out.has_explicit_ordinary_effort = true;
        const raw_mode = p.thinking orelse {
            if (budget) |b| prefs.thinking = .{ .enabled = b };
            return;
        };
        p.out.has_explicit_ordinary_effort = true;
        const mode = util.trimSpace(raw_mode);
        const Mode = enum { auto, adaptive, enabled, disabled };
        const parsed: Mode = inline for (std.enums.values(Mode)) |m| {
            if (std.ascii.eqlIgnoreCase(mode, @tagName(m))) break m;
        } else return p.fail("Error: Invalid thinking mode: {s}. Valid values are: auto, adaptive, enabled, disabled.", .{raw_mode});
        if (budget != null and (parsed == .adaptive or parsed == .disabled))
            return p.fail("Error: --thinking-budget cannot be used with --thinking {t}.", .{parsed});
        switch (parsed) {
            .auto => ov.reset_thinking = true,
            .adaptive => prefs.thinking = .adaptive,
            .disabled => prefs.thinking = .disabled,
            .enabled => prefs.thinking = .{ .enabled = budget orelse
                return p.fail("Error: --thinking enabled requires --thinking-budget <tokens>.", .{}) },
        }
    }
};

/// Splits at commas and spaces that are not inside parentheses.
pub fn splitTools(arena: Allocator, out: *std.ArrayList([]const u8), text: []const u8) Allocator.Error!void {
    var depth: usize = 0;
    var start: usize = 0;
    for (text, 0..) |ch, i| switch (ch) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        ',', ' ' => if (depth == 0) {
            const s = util.trimSpace(text[start..i]);
            if (s.len > 0) try out.append(arena, s);
            start = i + 1;
        },
        else => {},
    };
    const s = util.trimSpace(text[start..]);
    if (s.len > 0) try out.append(arena, s);
}

fn envValue(env: *const Environ.Map, name: []const u8) ?[]const u8 {
    const s = util.trimSpace(util.getenv(env, name));
    return if (s.len > 0) s else null;
}

fn allDigits(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return s.len > 0;
}

fn positiveInt(raw: []const u8) ?u32 {
    const s = util.trimSpace(raw);
    if (!allDigits(s) or s[0] == '0') return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

/// Canonical name of a permission mode, ignoring case and punctuation.
pub fn permissionMode(raw: []const u8) ?[]const u8 {
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    for (raw) |c| if (std.ascii.isAlphanumeric(c)) {
        if (n == buf.len) return null;
        buf[n] = std.ascii.toLower(c);
        n += 1;
    };
    const names: std.StaticStringMap([]const u8) = comptime .initComptime(.{
        .{ "default", "default" },                      .{ "plan", "plan" },               .{ "auto", "auto" },
        .{ "acceptedits", "accept_edits" },             .{ "yolo", "bypass_permissions" }, .{ "dontask", "dont_ask" },
        .{ "bypasspermissions", "bypass_permissions" },
    });
    return names.get(buf[0..n]);
}

pub const usage =
    \\Usage: zoder -p [options] [prompt...]
    \\       zoder mcp login|logout|status [name]
    \\
    \\Headless qodercli. Reads the prompt from the arguments, stdin, or both.
    \\
    \\Options:
    \\  -p, --print                       Print the response and exit (required)
    \\  -m, --model <provider/model>      Model for this session
    \\      --list-models                 List configured models and exit
    \\  -w, --cwd <dir>                   Working directory
    \\      --worktree [name]             Start in a new git worktree
    \\      --config-dir <dir>            User configuration root (default ~/.qoder)
    \\  -o, --output-format <format>      text, json, or stream-json
    \\      --input-format <format>       text or stream-json
    \\      --include-partial-messages    Add stream events to stream-json output
    \\      --replay-user-messages        Echo user messages in stream-json output
    \\      --forward-subagent-text       Add text and thinking of agents to stream-json output
    \\      --system-prompt[-file] <s>    Replace the default system prompt
    \\      --append-system-prompt[-file] <s>
    \\                                    Append to the system prompt
    \\      --output-style <style>        Output style for this session
    \\      --settings <json|file>        Additional settings
    \\      --setting-sources <list>      user, project, local
    \\      --max-turns <count>           Model requests per prompt (0 = no limit)
    \\      --max-model-request-retries <count>
    \\                                    Maximum retries for model requests (0 disables)
    \\      --max-output-tokens <size>    16k or 32k
    \\      --reasoning-effort <level>    auto, none, low, medium, high, xhigh, max
    \\      --thinking <mode>             auto, adaptive, enabled, or disabled
    \\      --thinking-budget <tokens>    Fixed thinking budget
    \\      --context-window <size>       Context window in tokens
    \\      --permission-mode <mode>      default, plan, accept_edits, dont_ask, or
    \\                                    bypass_permissions
    \\      --yolo                        Same as --permission-mode bypass_permissions
    \\      --tools <names...>            Only these built-in tools
    \\      --allowed-tools <rules>       Rules that allow calls, such as "Bash(git *)"
    \\      --disallowed-tools <rules>    Rules that deny calls
    \\      --agent <type>                Type of agent that the main conversation is
    \\      --agents <json>               More types of agents: {"name": {"description": "…",
    \\                                    "prompt": "…"}}
    \\      --add-dir <dirs>              More directories the agent may use
    \\      --attachment <file>           Attach files or images to the prompt
    \\      --permission-prompt-tool <t>  Who answers permission questions: stdio, or a
    \\                                    tool of an SDK program
    \\      --mcp-config <json|file>      More MCP servers
    \\      --strict-mcp-config           Only the servers of --mcp-config
    \\      --allowed-mcp-server-names <names>
    \\                                    The only MCP servers that may run
    \\      --include-hook-events         Report hooks in stream-json output
    \\  -c, --continue                    Continue the latest session here
    \\  -r, --resume <id>                 Continue a session by id or list number
    \\      --fork-session                Continue in a copy of the session
    \\  -n, --name <name>                 Set a display name for this session
    \\      --session-id <id>             Id of the new session, a UUID
    \\      --list-sessions               List the sessions of this directory
    \\      --delete-session <index>      Delete a session by list number or id
    \\      --no-session-persistence      Do not write the session to disk
    \\      --fake-responses <file>       Replay recorded model responses (testing)
    \\  -d, --debug                       Diagnostics on stderr
    \\  -v, --version                     Print the version
    \\  -h, --help                        Print this help
    \\
;

// ---- tests ------------------------------------------------------------------

const TestArgs = struct {
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),

    fn run(t: *TestArgs, argv: []const []const u8) !ParseResult {
        var env = Environ.Map.init(t.arena.allocator());
        return parse(t.arena.allocator(), argv, &env);
    }
    fn ok(t: *TestArgs, argv: []const []const u8) !Args {
        const r = try t.run(argv);
        if (r == .fail) std.debug.print("unexpected failure: {s}\n", .{r.fail});
        return r.ok;
    }
    fn fails(t: *TestArgs, argv: []const []const u8, want: []const u8) !void {
        try std.testing.expectEqualStrings(want, (try t.run(argv)).fail);
    }
};

test "args: value forms, clusters and positionals" {
    var t: TestArgs = .{};
    defer t.arena.deinit();
    const a = try t.ok(&.{ "-p", "--model=a/b=c", "say", "-o", "json", "hi", "--max-turns", "0", "--output-style", "pirate" });
    try std.testing.expectEqualStrings("a/b=c", a.model.?);
    try std.testing.expectEqualStrings("say hi", a.prompt.?);
    try std.testing.expectEqual(OutputFormat.json, a.output_format.?);
    try std.testing.expectEqual(0, a.max_turns.?);
    try std.testing.expectEqualStrings("pirate", a.output_style.?);
    const b = try t.ok(&.{ "-pdmx/y", "--", "-m" });
    try std.testing.expect(b.debug and b.print);
    try std.testing.expectEqualStrings("x/y", b.model.?);
    // As in QC, an unknown long option is reported even after "--".
    try t.fails(&.{ "-p", "--", "--nope" }, "error: unknown option '--nope'");
    try t.fails(&.{ "-p", "hi", "--nope=1" }, "error: unknown option '--nope'");
    try t.fails(&.{ "-p", "hi", "--yolo=false" }, "error: unknown option '--yolo'");
    try std.testing.expectEqualStrings("yo", (try t.ok(&.{ "--prompt", "yo" })).prompt.?);
}

test "args: lists and sources" {
    var t: TestArgs = .{};
    defer t.arena.deinit();
    const a = try t.ok(&.{ "-p", "--setting-sources", "user,local", "--setting-sources=bad, project", "--add-dir", "a,b", "--add-dir", "c", "--attachment", "pic.png", "--attachment", "notes.txt", "--tools", "Read", "Edit", "-q", "x" });
    try std.testing.expectEqualSlices(settings.Source, &.{ .user, .local, .project }, a.setting_sources.?);
    try std.testing.expectEqual(3, a.add_dirs.len);
    try std.testing.expectEqual(2, a.attachments.len);
    try std.testing.expectEqualStrings("pic.png", a.attachments[0]);
    try std.testing.expectEqualStrings("notes.txt", a.attachments[1]);
    try std.testing.expectEqual(2, a.tools.?.len);
    try std.testing.expectEqualStrings("--quiet", a.ignored[0]);
}

test "args: sessions and rules" {
    var t: TestArgs = .{};
    defer t.arena.deinit();
    const a = try t.ok(&.{ "-p", "-r", "--fork-session", "--allowed-tools", "Bash(git log, x), Read Edit", "--allowed-tools=Glob", "--tools", "" });
    try std.testing.expectEqualStrings("", a.resume_id.?);
    try std.testing.expect(a.fork_session and !a.continue_latest);
    try std.testing.expectEqual(4, a.allowed_tools.len);
    try std.testing.expectEqualStrings("Bash(git log, x)", a.allowed_tools[0]);
    try std.testing.expectEqual(0, a.tools.?.len);
    try std.testing.expect((try t.ok(&.{"--list-sessions"})).list_sessions);
    try std.testing.expect((try t.ok(&.{"--list-models"})).list_models);
    try std.testing.expectEqualStrings("1", (try t.ok(&.{ "--delete-session", "1" })).delete_session.?);
    try std.testing.expectEqualStrings("", (try t.ok(&.{ "--delete-session", "" })).delete_session.?);
    try std.testing.expectEqualStrings("Fix login", (try t.ok(&.{ "-p", "-n", "  Fix login  " })).name.?);
    try std.testing.expect((try t.ok(&.{ "-p", "--name", "   " })).name == null);
    try std.testing.expectEqual(@as(u64, 0), (try t.ok(&.{ "-p", "--max-model-request-retries", "0" })).max_model_request_retries.?);
    try std.testing.expectEqual(@as(u64, 0), (try t.ok(&.{ "-p", "--max-model-request-retries", "-2" })).max_model_request_retries.?);
    try std.testing.expectEqual(@as(u64, 3), (try t.ok(&.{ "-p", "--max-model-request-retries", "3.9" })).max_model_request_retries.?);
    try std.testing.expectEqualStrings("7", (try t.ok(&.{ "-p", "-r", "7", "go" })).resume_id.?);
    try std.testing.expect((try t.ok(&.{"-p"})).tools == null);
}

test "args: messages" {
    var t: TestArgs = .{};
    defer t.arena.deinit();
    try t.fails(&.{ "-p", "x", "-f", "xml" }, "Invalid values:\n  Argument: output-format, Given: \"xml\", Choices: \"text\", \"json\", \"stream-json\"");
    try t.fails(&.{ "-p", "--max-turns", "-1" }, "error: option '--max-turns <count>' argument '-1' is invalid. --max-turns must be a non-negative integer (0 disables the limit)");
    try t.fails(&.{ "-p", "--max-model-request-retries", "nope" }, "Error: Invalid max model request retries: nope. Must be a finite number.");
    try t.fails(&.{ "-p", "--max-model-request-retries", "Infinity" }, "Error: Invalid max model request retries: Infinity. Must be a finite number.");
    try t.fails(&.{ "-p", "--max-model-request-retries", "   " }, "Error: Invalid max model request retries:    . Must be a finite number.");
    try t.fails(&.{"--delete-session"}, "error: option '--delete-session' argument missing");
    try t.fails(&.{ "-p", "-n" }, "error: option '--name' argument missing");
    try t.fails(&.{ "-p", "-c", "-r" }, "Cannot combine --continue, --resume, --remote, and --remote-session.");
    try t.fails(&.{ "-p", "--session-mirror" }, "Error: --session-mirror is not supported by zoder.");
    try t.fails(&.{ "-p", "--permission-mode", "auto" }, "Permission mode \"auto\" is not supported by zoder");
    try std.testing.expectEqualStrings("plan", (try t.ok(&.{ "-p", "--permission-mode", "plan" })).permission_mode.?);
    try std.testing.expectEqualStrings("bypass_permissions", (try t.ok(&.{ "-p", "--permission-mode", "plan", "--yolo" })).permission_mode.?);
    try std.testing.expectEqualStrings("bypass_permissions", (try t.ok(&.{ "-p", "--yolo", "--permission-mode", "plan" })).permission_mode.?);
    try t.fails(&.{ "-p", "hi", "--prompt", "yo" }, "Cannot use both a positional prompt and the --prompt flag together");
    try t.fails(&.{ "-p", "--acp" }, "Error: --acp is not supported by zoder.");
    try t.fails(&.{"hi"}, "zoder only supports non-interactive mode. Use -p/--print.");
    try t.fails(&.{ "-p", "--thinking", "enabled" }, "Error: --thinking enabled requires --thinking-budget <tokens>.");
    try t.fails(&.{ "-p", "--thinking", "adaptive", "--thinking-budget", "5" }, "Error: --thinking-budget cannot be used with --thinking adaptive.");
    try t.fails(&.{ "-p", "-m" }, "error: option '--model' argument missing");
}

test "args: mcp is a subcommand only in first position" {
    var t: TestArgs = .{};
    defer t.arena.deinit();
    const login = (try t.run(&.{ "mcp", "login", "x", "--y" })).mcp;
    try std.testing.expectEqual(McpAction.login, login.action);
    try std.testing.expectEqual(2, login.argv.len);
    try t.fails(&.{ "mcp", "foo" }, "Error: unsupported subcommand \"mcp foo\". Supported: login, logout, status.");
    try t.fails(&.{"mcp"}, "Error: unsupported subcommand \"mcp\". Supported: login, logout, status.");
    try std.testing.expectEqualStrings("mcp", (try t.ok(&.{ "-p", "mcp" })).prompt.?);
}

test "args: version and help win over later problems" {
    var t: TestArgs = .{};
    defer t.arena.deinit();
    try std.testing.expect((try t.run(&.{ "-v", "--nope" })) == .version);
    try std.testing.expect((try t.run(&.{ "-p", "-h" })) == .help);
}

test "args: environment fills gaps" {
    var t: TestArgs = .{};
    defer t.arena.deinit();
    const a = t.arena.allocator();
    var env = Environ.Map.init(a);
    try env.put("QODER_MODEL", " p/env ");
    try env.put("QODER_PERMISSION_MODE", "acceptEdits");
    try env.put("QODER_WORKING_DIR", "/w");
    const got = (try parse(a, &.{ "-p", "--workspace", "/ws" }, &env)).ok;
    try std.testing.expectEqualStrings("p/env", got.model.?);
    try std.testing.expectEqualStrings("accept_edits", got.permission_mode.?);
    try std.testing.expectEqualStrings("/ws", got.cwd.?);
    try std.testing.expectEqualStrings("p/cli", (try parse(a, &.{ "-p", "-m", "p/cli" }, &env)).ok.model.?);
}

test "args: model overrides" {
    var t: TestArgs = .{};
    defer t.arena.deinit();
    const a = try t.ok(&.{ "-p", "--max-output-tokens", "16k", "--reasoning-effort", "ULTRACODE", "--thinking-budget", "9", "--context-window", "1000" });
    try std.testing.expectEqual(16384, a.overrides.preferences.max_output_tokens.?);
    try std.testing.expectEqual(providers.Effort.xhigh, a.overrides.preferences.effort.?);
    try std.testing.expectEqual(9, a.overrides.preferences.thinking.?.enabled);
    try std.testing.expect((try t.ok(&.{ "-p", "--max-output-tokens", "100" })).overrides.preferences.max_output_tokens == null);
    try std.testing.expect((try t.ok(&.{ "-p", "--reasoning-effort", "auto" })).overrides.reset_effort);
}

test "args: --proxy validation" {
    var t: TestArgs = .{};
    defer t.arena.deinit();

    try std.testing.expectEqualStrings("http://127.0.0.1:8080", (try t.ok(&.{ "-p", "--proxy", "  http://127.0.0.1:8080  " })).proxy.?);
    try std.testing.expectEqualStrings("HTTP://127.0.0.1:8080", (try t.ok(&.{ "-p", "--proxy", "HTTP://127.0.0.1:8080" })).proxy.?);
    try std.testing.expectEqualStrings("https://alice:secret@proxy.local:8443", (try t.ok(&.{ "-p", "--proxy", "https://alice:secret@proxy.local:8443" })).proxy.?);
    try std.testing.expectEqualStrings("socks5://127.0.0.1:1080", (try t.ok(&.{ "-p", "--proxy", "  socks5://127.0.0.1:1080  " })).proxy.?);
    try std.testing.expectEqualStrings("socks5h://alice:secret@127.0.0.1:1080", (try t.ok(&.{ "-p", "--proxy", "socks5h://alice:secret@127.0.0.1:1080" })).proxy.?);
    try std.testing.expectEqualStrings("SOCKS://[::1]:1080", (try t.ok(&.{ "-p", "--proxy", "SOCKS://[::1]:1080" })).proxy.?);
    try std.testing.expectEqualStrings("socks5://proxy.local", (try t.ok(&.{ "-p", "--proxy", "socks5://proxy.local" })).proxy.?);

    const long_user: [256]u8 = @splat('a');
    const too_long_creds = "socks5://" ++ long_user ++ ":s3cr3t@127.0.0.1:1080";
    for ([_][]const u8{
        "socks4://alice:s3cr3t@127.0.0.1:1080",
        "socks4a://alice:s3cr3t@127.0.0.1:1080",
        "ftp://alice:s3cr3t@nope:21",
        "socks5://alice:@127.0.0.1:1080",
        "socks5://:s3cr3t@127.0.0.1:1080",
        "socks5://alice@127.0.0.1:1080",
        "socks5://[127.0.0.1]:1080",
        "socks5://[example.com]:1080",
        "socks5://[::1]junk:1080",
        too_long_creds,
        "",
        "   ",
        "127.0.0.1:8080",
        "http://",
        "socks5://",
        "http://alice:s3cr3t@",
        "://alice:s3cr3t@bad",
    }) |bad| {
        const res = try t.run(&.{ "-p", "--proxy", bad });
        try std.testing.expect(res == .fail);
        try std.testing.expect(std.mem.find(u8, res.fail, "--proxy") != null);
        try std.testing.expect(std.mem.find(u8, res.fail, "http://") != null);
        try std.testing.expect(std.mem.find(u8, res.fail, "https://") != null);
        try std.testing.expect(std.mem.find(u8, res.fail, "socks5://") != null);
        try std.testing.expect(std.mem.find(u8, res.fail, "alice") == null);
        try std.testing.expect(std.mem.find(u8, res.fail, "s3cr3t") == null);
    }
}

test "args: --worktree, --resume-session-at and --resume-drops-turn" {
    var t: TestArgs = .{};
    defer t.arena.deinit();

    // --worktree optional value forms.
    const w_auto = try t.ok(&.{ "--worktree", "-p", "hi" });
    try std.testing.expectEqualStrings("", w_auto.worktree.?);
    try std.testing.expectEqualStrings("hi", w_auto.prompt.?);

    const w_named = try t.ok(&.{ "-p", "--worktree", "feat-1", "hi" });
    try std.testing.expectEqualStrings("feat-1", w_named.worktree.?);
    try std.testing.expectEqualStrings("hi", w_named.prompt.?);

    const w_eq = try t.ok(&.{ "-p", "--worktree=user/feat-2", "hi" });
    try std.testing.expectEqualStrings("user/feat-2", w_eq.worktree.?);

    const w_pr = try t.ok(&.{ "-p", "--worktree", "#42", "review" });
    try std.testing.expectEqualStrings("#42", w_pr.worktree.?);

    // --resume-session-at and --resume-drops-turn require a value.
    const r = try t.ok(&.{ "-p", "--resume", "s1", "--resume-session-at", "msg-1", "--resume-drops-turn", "turn-2", "go" });
    try std.testing.expectEqualStrings("s1", r.resume_id.?);
    try std.testing.expectEqualStrings("msg-1", r.resume_session_at.?);
    try std.testing.expectEqualStrings("turn-2", r.resume_drops_turn.?);
    try std.testing.expectEqualStrings("go", r.prompt.?);

    try t.fails(&.{ "-p", "--resume-session-at" }, "error: option '--resume-session-at' argument missing");
    try t.fails(&.{ "-p", "--resume-drops-turn" }, "error: option '--resume-drops-turn' argument missing");
}
