//! The `qodercli-zig` command: parse arguments, load configuration, build the
//! runtime and its services, run one headless session.

const std = @import("std");
const q = @import("qodercli");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const exit_code = q.exit_code;

const max_prompt_file_bytes = 4 << 20;
const max_fake_file_bytes = 64 << 20;

pub fn main(init: std.process.Init) !u8 {
    q.platform.ignoreSigpipe();
    var err_buf: [1024]u8 = undefined;
    var err_file = Io.File.stderr().writerStreaming(init.io, &err_buf);
    var out_buf: [64 * 1024]u8 = undefined;
    var out_file = Io.File.stdout().writerStreaming(init.io, &out_buf);
    var app: App = .{
        .gpa = init.gpa,
        .arena = init.arena.allocator(),
        .io = init.io,
        .env = init.environ_map,
        .stdout = &out_file.interface,
        .stderr = &err_file.interface,
    };
    const argv = try init.minimal.args.toSlice(app.arena);
    const code = app.run(argv[@min(1, argv.len)..]) catch |e| switch (e) {
        error.Exit => app.code,
        error.OutOfMemory => blk: {
            app.stderr.writeAll("Error: out of memory\n") catch {};
            break :blk exit_code.failure;
        },
    };
    app.stdout.flush() catch {};
    app.stderr.flush() catch {};
    // The input thread is stuck in a read; leave without waiting for it.
    if (app.leave_now) std.c._exit(code);
    return code;
}

const App = struct {
    gpa: Allocator,
    /// Lives as long as the process.
    arena: Allocator,
    io: Io,
    env: *Environ.Map,
    /// `env` without what the `.env` of a project added.
    trusted_env: Environ.Map = undefined,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    code: u8 = exit_code.failure,
    leave_now: bool = false,

    const Error = error{ OutOfMemory, Exit };

    fn fail(app: *App, code: u8, comptime fmt: []const u8, args: anytype) Error {
        app.stderr.print(fmt, args) catch {};
        app.code = code;
        return error.Exit;
    }

    fn warn(app: *App, comptime fmt: []const u8, args: anytype) void {
        app.stderr.print(fmt ++ "\n", args) catch {};
        app.stderr.flush() catch {};
    }

    fn run(app: *App, argv: []const []const u8) Error!u8 {
        const a = app.arena;
        const process_cwd = std.process.currentPathAlloc(app.io, a) catch |e| return app.fail(1, "Error: cannot read the working directory: {t}\n", .{e});

        // `.env` can supply argument defaults, but where it is depends on the
        // arguments, so they are parsed again after loading it.
        var args = try app.parseArgs(argv) orelse return app.code;
        const cwd = try app.resolveCwd(process_cwd, args.cwd);
        const paths = q.paths.resolve(a, app.env, args.config_dir, process_cwd) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidDirName => return app.fail(1, "Error: {s}\n", .{q.paths.invalid_dir_name_message}),
        };
        const project_dir = try paths.projectDir(a, cwd);
        const own = try q.settings.ownsProject(a, app.io, .{ .cwd = cwd, .home = paths.home, .project_dir = project_dir, .user_root = paths.user_root });
        app.trusted_env = try q.env.loadDotEnv(a, app.io, app.env, if (own) null else project_dir, paths.user_root);
        args = try app.parseArgs(argv) orelse return app.code;
        if (args.debug) for (args.ignored) |name| app.warn("{s} has no effect in headless mode.", .{name});

        var diagnostic: []const u8 = "";
        const settings = q.settings.load(a, app.io, .{
            .user_root = paths.user_root,
            .project_dir = project_dir,
            .cwd = cwd,
            .home = paths.home,
            .sources = args.setting_sources,
            .flag = args.settings,
            .process_cwd = process_cwd,
            .env = app.env,
            .diagnostic = &diagnostic,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidFlag => return app.fail(1, "{s}\n", .{diagnostic}),
        };
        for (settings.warnings) |w| app.warn("{s}", .{w});
        const data: q.paths.DataPaths = try .init(a, app.env, process_cwd, cwd);
        if (args.list_sessions) {
            app.stdout.writeAll(try q.choose.listing(a, app.io, data, cwd)) catch {};
            return exit_code.success;
        }

        const format = args.output_format orelse blk: {
            const name = settings.string(&.{ "output", "format" }) orelse break :blk .text;
            break :blk std.meta.stringToEnum(q.args.OutputFormat, name) orelse .text;
        };
        if (q.headless.incompatibility(args, format)) |message| return app.fail(1, "{s}\n", .{message});

        if (args.proxy) |url| for ([_][]const u8{ "http_proxy", "https_proxy" }) |name| try app.env.put(name, url);
        return app.runSession(.{ .args = args, .settings = settings, .format = format, .cwd = cwd, .paths = paths, .data = data });
    }

    /// null when the arguments asked for something other than a session.
    fn parseArgs(app: *App, argv: []const []const u8) Error!?q.args.Args {
        switch (try q.args.parse(app.arena, argv, app.env)) {
            .ok => |args| return args,
            .version => app.stdout.print("{s}\n", .{q.version}) catch {},
            .help => app.stdout.writeAll(q.args.usage) catch {},
            .mcp => |cmd| {
                app.code = q.mcp_command.run(.{ .stderr = app.stderr }, cmd);
                return null;
            },
            .fail => |message| return app.fail(exit_code.failure, "{s}\n", .{message}),
        }
        app.code = exit_code.success;
        return null;
    }

    fn resolveCwd(app: *App, process_cwd: []const u8, flag: ?[]const u8) Error![]const u8 {
        const wanted = if (flag) |f| try std.fs.path.resolve(app.arena, &.{ process_cwd, f }) else process_cwd;
        var dir = Io.Dir.cwd().openDir(app.io, wanted, .{}) catch |e| return app.fail(exit_code.input, "Error: cannot use working directory {s}: {t}\n", .{ wanted, e });
        defer dir.close(app.io);
        return Io.Dir.cwd().realPathFileAlloc(app.io, wanted, app.arena) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => wanted,
        };
    }

    fn textOrFile(app: *App, text: ?[]const u8, file: ?[]const u8, cwd: []const u8) Error!?[]const u8 {
        // As in QC, text wins over a file, and an empty value is no value: the
        // Python SDK passes `--system-prompt ""` to ask for the default prompt.
        if (text) |t| if (t.len > 0) return t;
        const name = file orelse return null;
        if (name.len == 0) return null;
        const full = try std.fs.path.resolve(app.arena, &.{ cwd, name });
        return Io.Dir.cwd().readFileAlloc(app.io, full, app.arena, .limited(max_prompt_file_bytes)) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => app.fail(1, "Error: cannot read system prompt file {s}: {t}\n", .{ full, e }),
        };
    }

    const Plan = struct {
        args: q.args.Args,
        settings: q.settings.Settings,
        format: q.args.OutputFormat,
        cwd: []const u8,
        paths: q.paths.Paths,
        data: q.paths.DataPaths,
    };

    fn permissionMode(app: *App, plan: Plan) Error!q.contracts.PermissionMode {
        const Mode = q.contracts.PermissionMode;
        const disabled = q.permission.bypassDisabled(plan.settings);
        if (plan.args.permission_mode) |m| {
            const mode = std.meta.stringToEnum(Mode, m).?; // validated by `args`
            if (mode == .bypass_permissions and disabled) return app.fail(exit_code.failure, "{s}\n", .{q.permission.disabled_text});
            return mode;
        }
        const raw = plan.settings.string(&.{ "general", "defaultPermissionMode" }) orelse return .default;
        const mode = std.meta.stringToEnum(Mode, q.args.permissionMode(raw) orelse "") orelse {
            app.warn("Invalid default permission mode \"{s}\" in settings. Falling back to \"default\".", .{raw});
            return .default;
        };
        if (mode == .auto or mode == .plan) {
            app.warn("Permission mode \"{s}\" is not supported by qodercli-zig. Falling back to \"default\".", .{raw});
            return .default;
        }
        if (mode == .bypass_permissions and disabled) {
            app.warn("{s} Falling back to \"default\".", .{q.permission.disabled_text});
            return .default;
        }
        return mode;
    }

    fn settingList(app: *App, s: q.settings.Settings, keys: []const []const u8) Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (q.json.items(s.get(keys) orelse .null)) |x| if (x == .string) try out.append(app.arena, x.string);
        return out.items;
    }

    /// Real paths of `--add-dir` and `permissions.additionalDirectories`.
    fn addedDirs(app: *App, plan: Plan) Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        const configured = try app.settingList(plan.settings, &.{ "permissions", "additionalDirectories" });
        for ([_][]const []const u8{ plan.args.add_dirs, configured }) |list| for (list) |raw| {
            const tilde = raw.len > 0 and raw[0] == '~' and (raw.len == 1 or raw[1] == '/');
            const full = if (tilde)
                try std.fs.path.resolve(app.arena, &.{ plan.paths.home, std.mem.trimStart(u8, raw[1..], "/") })
            else
                try std.fs.path.resolve(app.arena, &.{ plan.cwd, raw });
            const real = Io.Dir.cwd().realPathFileAlloc(app.io, full, app.arena) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    app.warn("Skipping additional directory {s}: {t}", .{ full, e });
                    continue;
                },
            };
            const dir = if (Io.Dir.cwd().statFile(app.io, real, .{})) |st| st.kind == .directory else |_| false;
            if (dir) try out.append(app.arena, real) else app.warn("Skipping additional directory {s}: not a directory", .{full});
        };
        return out.items;
    }

    /// How commands see the environment: without the keys of model providers.
    fn childEnv(app: *App, plan: Plan) Error!q.child_env.Options {
        const a = app.arena;
        const redaction = [_][]const u8{ "security", "environmentVariableRedaction" };
        var extra: std.ArrayList([2][]const u8) = .empty;
        // What the settings spell out is given on purpose.
        if (plan.settings.get(&.{"env"})) |v| if (v == .object) for (v.object.keys(), v.object.values()) |key, x| {
            if (x == .string) try extra.append(a, .{ key, x.string });
        };
        const enabled = plan.settings.get(&(redaction ++ .{"enabled"}));
        return .{
            .hidden = try plan.settings.secretNames(a),
            .redact = enabled != null and enabled.? == .bool and enabled.?.bool,
            .allowed = try app.settingList(plan.settings, &(redaction ++ .{"allowed"})),
            .blocked = try app.settingList(plan.settings, &(redaction ++ .{"blocked"})),
            .extra = extra.items,
        };
    }

    /// Tools that `--tools` leaves out, in the form of deny rules.
    fn leftOut(app: *App, plan: Plan, builtin: []const q.contracts.Tool) Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        const wanted = plan.args.tools orelse blk: {
            const core = plan.settings.get(&.{ "tools", "core" }) orelse return &.{};
            if (core != .array) return &.{};
            var list: std.ArrayList([]const u8) = .empty;
            for (core.array.items) |x| if (x == .string) try q.args.splitTools(app.arena, &list, x.string);
            break :blk list.items;
        };
        for (wanted) |w| if (std.ascii.eqlIgnoreCase(w, "default")) return &.{};
        for (builtin) |t| {
            for (wanted) |w| {
                if (std.mem.eql(u8, w, t.spec.name)) break;
            } else try out.append(app.arena, t.spec.name);
        }
        return out.items;
    }

    fn runSession(app: *App, plan: Plan) Error!u8 {
        const a = app.arena;
        const args = plan.args;
        const mode = try app.permissionMode(plan);
        const add_dirs = try app.addedDirs(plan);
        const override = try app.textOrFile(args.system_prompt, args.system_prompt_file, plan.cwd);
        const append = try app.textOrFile(args.append_system_prompt, args.append_system_prompt_file, plan.cwd);

        const choice = switch (try q.choose.choose(a, app.io, plan.data, plan.cwd, .{
            .session_id = args.session_id,
            .latest = args.continue_latest,
            .wanted = args.resume_id,
            .fork = args.fork_session,
            .persist = !args.no_session_persistence,
        })) {
            .ok => |x| x,
            .fail => |message| return app.fail(exit_code.input, "{s}\n", .{message}),
        };
        const stdio_prompts = if (args.deferred.permission_prompt_tool) |t| std.ascii.eqlIgnoreCase(t, "stdio") else false;
        const sdk = q.util.getenv(app.env, "QODER_AGENT_SDK_ENTRYPOINT").len > 0;
        const lines = args.input_format == .@"stream-json";
        // Scripts that only write user messages keep the plain session.
        const controlled = stdio_prompts or (sdk and lines);
        if (controlled and plan.format != .@"stream-json")
            return app.fail(exit_code.failure, "Error: --permission-prompt-tool=stdio requires --output-format=stream-json.\n", .{});
        if (controlled and !lines and (args.prompt == null or args.prompt.?.len == 0))
            return app.fail(exit_code.input, "Error: --permission-prompt-tool=stdio needs the prompt as an argument, because stdin carries the answers.\n", .{});
        const declared_servers = switch (try q.mcp_config.load(a, app.io, plan.cwd, args.deferred.mcp_config)) {
            .ok => |names| names,
            .fail => |message| return app.fail(exit_code.failure, "{s}\n", .{message}),
        };
        if (declared_servers.len > 0 and !(sdk and lines))
            return app.fail(exit_code.failure, "Error: MCP servers of type \"sdk\" need an SDK that runs them.\n", .{});
        const loaded = choice.loaded orelse q.resume_session.Loaded{};
        if (loaded.bad_lines > 0) app.warn("Warning: {d} damaged lines of the session were skipped.", .{loaded.bad_lines});
        if (loaded.broken_chain) app.warn("Warning: the start of the session is missing.", .{});

        const rt = try q.Runtime.init(app.gpa, app.io, .{ .env = app.env });
        defer if (!app.leave_now) rt.deinit();

        var fake: ?q.fake.FakeProvider = if (args.fake_responses) |file| try app.loadFake(file, args.model) else null;
        var custom: q.custom.CustomProvider = undefined;
        var catalog: q.providers.Catalog = .{};
        var model_key: []const u8 = undefined;
        var display: []const u8 = undefined;
        var wire_model: []const u8 = undefined;
        var provider: q.contracts.Provider = undefined;
        if (fake) |*f| {
            provider = f.provider();
            model_key = f.model.key;
            display = f.model.display_name;
            wire_model = f.model.id;
        } else {
            var warnings: std.ArrayList([]const u8) = .empty;
            catalog = try q.providers.load(a, app.env, &app.trusted_env, plan.settings, &warnings);
            for (warnings.items) |w| app.warn("{s}", .{w});
            model_key = args.model orelse loaded.model orelse plan.settings.string(&.{ "model", "name" }) orelse "";
            if (catalog.find(model_key)) |ref| {
                display = ref.model.display_name;
                wire_model = ref.model.id;
            } else {
                // The host can still choose a model, for every request or for all.
                if (!controlled) return app.fail(exit_code.input, "{s}", .{try q.select.invalidModelText(a, catalog, model_key)});
                display = model_key;
                wire_model = model_key;
            }
            custom.init(rt, app.env, .{ .catalog = catalog, .settings = plan.settings, .overrides = args.overrides });
            provider = custom.provider();
        }
        // Runs before `rt.deinit`: jobs must end while their client exists.
        defer if (fake == null and !app.leave_now) {
            rt.root_cancel.set();
            while (rt.inflight > 0) rt.pumpOnce();
            custom.deinit();
        };

        var registry: q.contracts.Registry = .init(app.gpa);
        defer registry.deinit();
        var host: q.ToolHost = .{ .rt = rt, .data = plan.data, .home = plan.paths.home, .config_dir_name = plan.paths.dir_name };
        var inbox: q.inbox = .init(app.gpa);
        defer inbox.deinit();
        var tasks: q.tasks = .{ .rt = rt, .output = undefined, .inbox = &inbox };
        defer if (!app.leave_now) tasks.deinit();
        var bash: q.bash_tool.Bash = .{
            .host = &host,
            .tasks = &tasks,
            .env = try app.childEnv(plan),
            .background_timeout_ms = if (args.input_format == .text) 600_000 else 1_800_000,
        };
        var builtin: std.ArrayList(q.contracts.Tool) = .empty;
        try builtin.appendSlice(a, &.{
            try bash.tool(a),
            try q.edit_tool.tool(a, &host),
            try q.glob_tool.tool(a, &host),
            try q.grep_tool.tool(a, &host),
            try q.read_tool.tool(a, &host),
            try q.task_stop.tool(a, &tasks),
            try q.write_tool.tool(a, &host),
        });
        const test_tools = std.mem.eql(u8, q.util.getenv(app.env, "QODERCLI_ZIG_TEST_TOOLS"), "1");
        if (test_tools) try builtin.append(a, try q.stub.tool(a));
        registry.setOwned(.builtin, builtin.items) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Conflict => unreachable, // the registry is empty
        };

        const engine = try q.permission.init(rt, .{
            .settings = plan.settings,
            .home = plan.paths.home,
            .data = plan.data,
            .config_dir_name = plan.paths.dir_name,
            .allowed = args.allowed_tools,
            .disallowed = try std.mem.concat(a, []const u8, &.{ args.disallowed_tools, try app.leftOut(plan, builtin.items) }),
            // The history of a copied session still points at these files.
            .readable = if (choice.source) |id| try a.dupe([]const u8, &.{try plan.data.toolResults(a, id)}) else &.{},
            .mode = mode,
        });
        defer if (!app.leave_now) engine.deinit();
        host.engine = engine;
        if (test_tools) engine.test_recheck_ms = std.fmt.parseInt(u32, q.util.getenv(app.env, "QODERCLI_ZIG_TEST_RECHECK_MS"), 10) catch 0;
        const names = try a.alloc([]const u8, builtin.items.len);
        for (names, builtin.items) |*n, t| n.* = t.spec.name;
        for (try engine.warnings(a, names)) |w| app.warn("{s}", .{w});
        const prompt_tool = if (stdio_prompts) null else args.deferred.permission_prompt_tool;
        const hidden = try std.mem.concat(a, []const u8, &.{ try engine.hiddenTools(a, names), if (prompt_tool) |t| try a.dupe([]const u8, &.{t}) else &.{} });
        const view = try q.contracts.ToolView.mainView(a, &registry, .{ .deny = hidden });

        var hooks: q.HookEngine = .{ .rt = rt };
        defer if (!app.leave_now) hooks.deinit();
        hooks.session.engine_mode = .{ .ptr = engine, .get = modeOf };
        if (!args.no_session_persistence) hooks.session.transcript_path = try plan.data.transcript(a, choice.id);
        var executor: q.executor.Executor = .{
            .registry = &registry,
            .hooks = hooks.hooks(),
            .engine = engine,
            .data = plan.data,
            .repeat_limit = q.executor.repeatLimit(app.env),
        };
        var emitter: q.Emitter = .{
            .rt = rt,
            .writer = app.stdout,
            .file = @alignCast(@fieldParentPtr("interface", app.stdout)),
            .format = switch (plan.format) {
                inline else => |f| @field(q.Emitter.Format, @tagName(f)),
            },
            .expose_usage = q.Emitter.exposesUsage(app.env),
        };
        const services: q.contracts.Services = .{
            .provider = provider,
            .registry = &registry,
            .tools = executor.runner(),
            .hooks = hooks.hooks(),
            .output = emitter.output(),
        };
        executor.output = emitter.output();
        var named: q.named_asker.NamedAsker = .{ .rt = rt, .registry = &registry, .name = prompt_tool orelse "" };
        if (prompt_tool != null) executor.asker = named.asker();
        tasks.output = emitter.output();
        const scope = try q.Scope.create(rt, .{
            .session_id = choice.id,
            .model_key = model_key,
            .max_turns = args.max_turns orelse q.Scope.default_max_turns,
            .cwd = plan.cwd,
            .permission_mode = mode,
            .tools = view,
            .add_dirs = add_dirs,
        });
        defer if (!app.leave_now) scope.release();

        var store: q.store.Store = undefined;
        store.init(rt, .{
            .header = .{
                .session_id = choice.id,
                .cwd = plan.cwd,
                .version = q.version,
                .git_branch = try q.instructions.gitBranch(a, app.io, plan.cwd),
            },
            .path = if (args.no_session_persistence) null else try plan.data.transcript(a, choice.id),
            .lock_path = try plan.data.lock(a, choice.id),
            .lock = choice.lock,
            .existing = choice.loaded != null and choice.source == null,
        });
        defer if (!app.leave_now) store.deinit();
        try app.restore(&store, choice.source, loaded.entries);
        try q.resume_session.restoreFiles(&scope.read_state, loaded.entries);

        const system: q.prompt.SystemOptions = .{ .override = override, .append = append, .tools = view, .user_root = plan.paths.user_root };
        var session: q.headless.Session = undefined;
        session.init(rt, &services, &emitter, scope, .{
            .args = args,
            .env = app.env,
            .user_root = plan.paths.user_root,
            .cwd = plan.cwd,
            .model_display = display,
            .model_wire = wire_model,
            .system = try q.prompt.system(a, system),
            .stderr = app.stderr,
            .engine = engine,
            .store = &store,
            .tasks = &tasks,
            .resumed = loaded.entries.len > 0,
        });
        var fake_manager: q.fake_manager.FakeManager = .{ .rt = rt };
        const with_manager = test_tools and std.mem.eql(u8, q.util.getenv(app.env, "QODERCLI_ZIG_TEST_MCP_MANAGER"), "1");
        var control: q.control_session.ControlSession = undefined;
        if (controlled) control.init(&session, &executor, .{
            .sdk = sdk and lines,
            .stdio_prompts = stdio_prompts,
            .home = plan.paths.home,
            .text_prompt = if (lines) null else args.prompt orelse "",
            .catalog = catalog,
            .hooks = &hooks,
            .custom = if (fake == null) &custom else null,
            .registry = &registry,
            .manager = if (with_manager) fake_manager.manager() else null,
            .oauth_limit_ms = (if (test_tools) std.fmt.parseInt(u64, q.util.getenv(app.env, "QODERCLI_ZIG_TEST_OAUTH_LIMIT_MS"), 10) catch null else null) orelse q.OAuth.default_limit_ms,
            .python = std.mem.eql(u8, q.util.getenv(app.env, "QODER_AGENT_SDK_ENTRYPOINT"), "sdk-py"),
            .declared_servers = declared_servers,
            .prompt_tool = prompt_tool,
            .prompt = system,
        });
        const code = try session.run();
        q.process.killLingering(app.io);
        if (session.abandoned_reader or (controlled and !control.finishInput())) {
            app.leave_now = true;
            return code;
        }
        // Finished Turns free themselves in the next round.
        rt.root_cancel.set();
        while (rt.busy()) rt.pumpOnce();
        if (controlled) control.deinit();
        session.deinit();
        return code;
    }

    fn modeOf(ptr: *const anyopaque, scope: *const q.contracts.Scope) q.contracts.PermissionMode {
        const engine: *const q.permission = @ptrCast(@alignCast(ptr));
        return engine.effectiveMode(scope);
    }

    /// Puts an earlier conversation into the log; one from another session
    /// gets new ids and is written.
    fn restore(app: *App, store: *q.store.Store, source: ?[]const u8, entries: []const q.contracts.Entry) Error!void {
        if (source == null) {
            for (entries) |e| try store.restore(e);
            return;
        }
        store.copying_from = source;
        defer store.copying_from = null;
        var parent: ?q.contracts.Uuid = null;
        for (entries) |e| {
            var copy = e;
            copy.uuid = q.ids.newUuid(app.io);
            copy.parent = parent;
            parent = copy.uuid;
            try store.copy(copy, e.uuid);
        }
    }

    fn loadFake(app: *App, file: []const u8, model: ?[]const u8) Error!q.fake.FakeProvider {
        const text = Io.Dir.cwd().readFileAlloc(app.io, file, app.arena, .limited(max_fake_file_bytes)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return app.fail(1, "Error: cannot read fake responses {s}: {t}\n", .{ file, e }),
        };
        const delay = std.fmt.parseInt(u64, q.util.getenv(app.env, "QODER_FAKE_STREAM_DELAY_MS"), 10) catch null;
        return q.fake.FakeProvider.init(app.arena, text, model, delay) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidResponses => app.fail(1, "Error: {s} is not a list of JSON responses\n", .{file}),
        };
    }
};
