//! The `zoder` command: parse arguments, load configuration, build the
//! runtime and its services, run one headless session.

const std = @import("std");
const q = @import("qodercli");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const exit_code = q.exit_code;

const max_prompt_file_bytes = 4 << 20;
const max_fake_file_bytes = 64 << 20;
const mcp_close_ms = 4_500;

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
    /// Set when the arguments ask for `mcp login` and the like.
    mcp: ?q.mcp_command.Options = null,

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

    fn writeStdout(app: *App, text: []const u8) u8 {
        app.stdout.writeAll(text) catch return exit_code.failure;
        app.stdout.flush() catch return exit_code.failure;
        return exit_code.success;
    }

    fn run(app: *App, argv: []const []const u8) Error!u8 {
        const a = app.arena;
        const process_cwd = std.process.currentPathAlloc(app.io, a) catch |e| return app.fail(1, "Error: cannot read the working directory: {t}\n", .{e});

        // `.env` can supply argument defaults, but where it is depends on the
        // arguments, so they are parsed again after loading it.
        var args = try app.parseArgs(argv) orelse return app.code;
        var cwd = try app.resolveCwd(process_cwd, args.cwd);
        const short_cmd = app.mcp != null or args.list_sessions or args.list_models or args.delete_session != null;
        const inherited_worktree: ?q.worktree_session.WorktreeSession.StartupRequest = switch (try q.worktree_session.WorktreeSession.resolveStartupRequest(a, app.env, null, cwd, !short_cmd)) {
            .none => null,
            .request => |req| blk: {
                if (req == .restore_inherited) {
                    const orig = req.restore_inherited.original_cwd;
                    if (orig.len > 0) {
                        const resolved = try std.fs.path.resolve(a, &.{ process_cwd, orig });
                        if (Io.Dir.cwd().realPathFileAlloc(app.io, resolved, a)) |real| {
                            if (Io.Dir.cwd().statFile(app.io, real, .{})) |st| {
                                if (st.kind == .directory) cwd = real;
                            } else |_| {}
                        } else |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => {},
                        }
                    }
                }
                break :blk req;
            },
            .err => |msg| return app.fail(exit_code.failure, "{s}\n", .{msg}),
        };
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
        if (!args.list_models or args.debug) for (settings.warnings) |w| app.warn("{s}", .{w});
        const data: q.paths.DataPaths = try .init(a, paths, cwd);
        if (args.proxy) |url| for ([_][]const u8{ "http_proxy", "https_proxy" }) |name| try app.env.put(name, url);
        if (app.mcp) |o| return app.runMcp(.{ .args = args, .settings = settings, .format = .text, .cwd = cwd, .paths = paths, .data = data }, o);
        if (args.list_sessions) return app.writeStdout(try q.choose.listingWithEnv(a, app.io, app.env, data, cwd));
        if (args.list_models) {
            var warnings: std.ArrayList([]const u8) = .empty;
            const catalog = try q.providers.load(a, app.env, &app.trusted_env, settings, &warnings);
            if (args.debug) for (warnings.items) |w| app.warn("{s}", .{w});
            if (try q.select.modelListText(a, catalog)) |text| return app.writeStdout(text);
            app.stderr.writeAll("Warning: no models available.\n") catch {};
            return exit_code.success;
        }
        if (args.delete_session) |wanted| {
            if (wanted.len == 0) return app.fail(exit_code.input, "Error: --delete-session requires a session identifier.\n", .{});
            switch (try q.choose.deleteSessionWithEnv(a, app.io, app.env, data, cwd, wanted)) {
                .deleted => |msg| return app.writeStdout(msg),
                .not_found => |msg| {
                    app.stderr.writeAll(msg) catch {};
                    return exit_code.success;
                },
                .busy, .failed => |msg| return app.fail(exit_code.failure, "{s}\n", .{msg}),
            }
        }

        const format = args.output_format orelse blk: {
            const name = settings.string(&.{ "output", "format" }) orelse break :blk .text;
            break :blk std.meta.stringToEnum(q.args.OutputFormat, name) orelse .text;
        };
        if (q.headless.incompatibility(args, format)) |message| return app.fail(1, "{s}\n", .{message});

        return app.runSession(.{ .args = args, .settings = settings, .format = format, .cwd = cwd, .paths = paths, .data = data, .inherited_worktree = inherited_worktree });
    }

    /// null when the arguments asked for something other than a session.
    fn parseArgs(app: *App, argv: []const []const u8) Error!?q.args.Args {
        switch (try q.args.parse(app.arena, argv, app.env)) {
            .ok => |args| return args,
            .version => app.stdout.print("{s}\n", .{q.version}) catch {},
            .help => app.stdout.writeAll(if (app.mcp != null) q.mcp_command.usage else q.args.usage) catch {},
            .mcp => |cmd| switch (try q.mcp_command.parse(app.arena, cmd)) {
                .fail => |message| return app.fail(exit_code.failure, "{s}\n", .{message}),
                .ok => |o| {
                    app.mcp = o;
                    // They know the options that say where servers are.
                    return app.parseArgs(try std.mem.concat(app.arena, []const u8, &.{ &.{"-p"}, o.rest }));
                },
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
        inherited_worktree: ?q.worktree_session.WorktreeSession.StartupRequest = null,
    };

    fn permissionMode(app: *App, plan: Plan) Error!q.contracts.PermissionMode {
        const Mode = q.contracts.PermissionMode;
        const disabled = q.permission.bypassDisabled(plan.settings);
        const plan_disabled = q.permission.planDisabled(plan.settings);
        if (plan.args.permission_mode) |m| {
            const mode = std.meta.stringToEnum(Mode, m).?; // validated by `args`
            if (mode == .bypass_permissions and disabled) return app.fail(exit_code.failure, "{s}\n", .{q.permission.disabled_text});
            if (mode == .plan and plan_disabled) {
                app.warn("Permission mode \"plan\" is disabled in your settings. Falling back to \"default\".", .{});
                return .default;
            }
            return mode;
        }
        const raw = plan.settings.string(&.{ "general", "defaultPermissionMode" }) orelse return .default;
        const mode = std.meta.stringToEnum(Mode, q.args.permissionMode(raw) orelse "") orelse {
            app.warn("Invalid default permission mode \"{s}\" in settings. Falling back to \"default\".", .{raw});
            return .default;
        };
        if (mode == .auto) {
            app.warn("Permission mode \"{s}\" is not supported by zoder. Falling back to \"default\".", .{raw});
            return .default;
        }
        if (mode == .plan and plan_disabled) {
            app.warn("Permission mode \"plan\" is disabled in your settings. Falling back to \"default\".", .{});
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
            if (!dir) {
                app.warn("Skipping additional directory {s}: not a directory", .{full});
                continue;
            }
            if (q.permission_paths.same(real, plan.cwd)) continue;
            const duplicate = for (out.items) |existing| {
                if (q.permission_paths.same(real, existing)) break true;
            } else false;
            if (!duplicate) try out.append(app.arena, real);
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

    /// The settings files that this run reads.
    fn savable(app: *App, plan: Plan) Error!std.EnumSet(q.contracts.RuleSource) {
        const listed = plan.args.setting_sources;
        const own = try q.settings.ownsProject(app.arena, app.io, .{ .cwd = plan.cwd, .home = plan.paths.home, .project_dir = plan.data.project_config, .user_root = plan.paths.user_root });
        var out: std.EnumSet(q.contracts.RuleSource) = .empty;
        for ([_]q.settings.Source{ .user, .project, .local }) |s| {
            if (listed) |l| if (std.mem.findScalar(q.settings.Source, l, s) == null) continue;
            if (own and s != .user) continue; // the home directory is no project
            out.insert(switch (s) {
                .user => .user,
                .project => .project,
                .local => .local,
            });
        }
        return out;
    }

    fn oauthStore(app: *App, data: q.paths.DataPaths) Error!q.oauth_store {
        return .init(app.arena, app.io, data, app.env);
    }

    fn callbackPort(app: *App) ?u16 {
        const port = std.fmt.parseInt(u16, q.util.trimSpace(q.util.getenv(app.env, "OAUTH_CALLBACK_PORT")), 10) catch return null;
        return if (port > 0) port else null;
    }

    fn runMcp(app: *App, plan: Plan, o: q.mcp_command.Options) Error!u8 {
        const servers = try app.mcpServers(plan);
        const rt = try q.Runtime.init(app.gpa, app.io, .{ .env = app.env });
        defer rt.deinit();
        var net: q.fetch.HttpClient = undefined;
        net.init(app.gpa, app.io, app.env);
        defer net.deinit();
        var registry: q.contracts.Registry = .init(app.gpa);
        defer registry.deinit();
        var sign_in: q.oauth_flow.SignIn = .{
            .rt = rt,
            .manager = undefined,
            .store = try app.oauthStore(plan.data),
            .client = &net,
            .warn = .{ .ptr = app, .func = warnText },
            .callback_port = app.callbackPort(),
        };
        defer sign_in.deinit();
        const manager = try q.McpManager.init(rt, .{
            .registry = &registry,
            .client = .{
                .rt = rt,
                .http = &net,
                .child_env = try app.childEnv(plan),
                .cwd = plan.cwd,
                .roots = &.{},
                .version = q.version,
                .auth = .{ .ptr = &sign_in, .func = q.oauth_flow.SignIn.sourceFor },
            },
            .host = .{ .registry = &registry, .data = plan.data },
            .selection = try app.mcpSelection(plan),
        });
        defer manager.deinit();
        sign_in.manager = manager;
        var command: q.mcp_command.Context = .{
            .rt = rt,
            .a = app.arena,
            .env = app.env,
            .stdout = app.stdout,
            .stderr = app.stderr,
            .o = o,
            .name = plan.args.prompt,
            .servers = servers,
            .manager = manager,
            .sign_in = &sign_in,
        };
        return q.mcp_command.run(&command);
    }

    fn runSession(app: *App, initial_plan: Plan) Error!u8 {
        var plan = initial_plan;
        const a = app.arena;
        const args = plan.args;
        const attachments = switch (try q.attachment.prepareCli(a, args.attachments, plan.cwd, plan.paths.home)) {
            .ok => |p| p,
            .too_many => return app.fail(exit_code.failure, "Error: too many attachments, only {d} allowed\n", .{q.attachment.max_cli_attachments}),
        };
        const mode = try app.permissionMode(plan);
        const add_dirs = try app.addedDirs(plan);
        const override = try app.textOrFile(args.system_prompt, args.system_prompt_file, plan.cwd);
        const append = try app.textOrFile(args.append_system_prompt, args.append_system_prompt_file, plan.cwd);

        const choice = switch (try q.choose.choose(a, app.io, plan.data, plan.cwd, .{
            .session_id = args.session_id,
            .latest = args.continue_latest,
            .wanted = args.resume_id,
            .resume_session_at = args.resume_session_at,
            .resume_drops_turn = args.resume_drops_turn,
            .fork = args.fork_session,
            .persist = !args.no_session_persistence,
            .env = app.env,
        })) {
            .ok => |x| x,
            .fail => |message| return app.fail(exit_code.input, "{s}\n", .{message}),
        };
        if (choice.project_dir) |pdir| plan.data.project = pdir;
        const stdio_prompts = if (args.deferred.permission_prompt_tool) |t| std.ascii.eqlIgnoreCase(t, "stdio") else false;
        const sdk = q.util.getenv(app.env, "QODER_AGENT_SDK_ENTRYPOINT").len > 0;
        const lines = args.input_format == .@"stream-json";
        const sdk_or_prompts = stdio_prompts or (sdk and lines);
        const headless_stream = lines and !sdk_or_prompts;
        const controlled = sdk_or_prompts or headless_stream;
        if (sdk_or_prompts and plan.format != .@"stream-json")
            return app.fail(exit_code.failure, "Error: --permission-prompt-tool=stdio requires --output-format=stream-json.\n", .{});
        if (sdk_or_prompts and !lines and (args.prompt == null or args.prompt.?.len == 0) and attachments.prefix.len == 0)
            return app.fail(exit_code.input, "Error: --permission-prompt-tool=stdio needs the prompt as an argument, because stdin carries the answers.\n", .{});
        const servers = try app.mcpServers(plan);
        var declared: std.ArrayList([]const u8) = .empty;
        for (servers) |s| if (s.kind == .sdk) {
            // One in a file, perhaps of a cloned repository, must not end the program.
            if (!(sdk and lines) and !std.mem.eql(u8, s.source, q.mcp_config.argument_source)) {
                app.warn("Ignoring MCP server \"{s}\" from {s}: servers of type \"sdk\" need an SDK that runs them.", .{ s.name, s.source });
            } else try declared.append(a, s.name);
        };
        if (declared.items.len > 0 and !(sdk and lines))
            return app.fail(exit_code.failure, "Error: MCP servers of type \"sdk\" need an SDK that runs them.\n", .{});
        const loaded = choice.loaded orelse q.resume_session.Loaded{};
        if (choice.source != null) if (loaded.worktree_session) |wt| {
            // Match QC `artifactProjectRoot`: store a worktree fork's transcript
            // under the original project bucket so it survives worktree removal.
            plan.data.project = try std.fs.path.join(a, &.{ plan.data.root, "projects", try q.paths.encodeProject(a, wt.original_cwd) });
            if (args.session_id != null and q.util.exists(app.io, try plan.data.transcript(a, choice.id))) {
                return app.fail(exit_code.input, "Session ID {s} is already in use.\n", .{choice.id});
            }
        };
        if (loaded.bad_lines > 0) app.warn("Warning: {d} damaged lines of the session were skipped.", .{loaded.bad_lines});
        if (loaded.broken_chain) app.warn("Warning: the start of the session is missing.", .{});
        if (loaded.recovery.strip_images_through != null) app.warn("{s}", .{q.recovery.resumedWarning()});

        const rt = try q.Runtime.init(app.gpa, app.io, .{ .env = app.env });
        defer if (!app.leave_now) rt.deinit();

        var fake: ?q.fake.FakeProvider = if (args.fake_responses) |file| try app.loadFake(file, args.model) else null;
        var custom: q.custom.CustomProvider = undefined;
        var catalog: q.providers.Catalog = .{};
        var model_key: []const u8 = undefined;
        var display: []const u8 = undefined;
        var wire_model: []const u8 = undefined;
        var provider: q.contracts.Provider = undefined;
        const agent_name = args.agent orelse plan.settings.string(&.{"agent"});
        var no_model = false;
        if (fake) |*f| {
            provider = f.provider();
            model_key = f.model.key;
            display = f.model.display_name;
            wire_model = f.model.id;
        } else {
            var warnings: std.ArrayList([]const u8) = .empty;
            catalog = try q.providers.load(a, app.env, &app.trusted_env, plan.settings, &warnings);
            for (warnings.items) |w| app.warn("{s}", .{w});
            const configured = plan.settings.string(&.{ "model", "name" }) orelse "";
            // A session of qodercli can have used a model of a Qoder account,
            // whose name has no provider. When falling back to the last
            // assistant message, also try `<customProviderId>/<model>` and
            // ignore unknown wire model snapshots without failing resume.
            const resumed: ?[]const u8 = if (loaded.model) |m| blk: {
                if (loaded.runtime_config.model != null) {
                    break :blk if (catalog.find(m) != null or std.mem.findScalar(u8, m, '/') != null) m else null;
                }
                if (catalog.find(m)) |ref| break :blk ref.model.key;
                if (loaded.model_provider) |prov| {
                    const qualified = try std.fmt.allocPrint(a, "{s}/{s}", .{ prov, m });
                    if (catalog.find(qualified)) |ref| break :blk ref.model.key;
                }
                break :blk null;
            } else null;
            model_key = args.model orelse resumed orelse configured;
            if (args.model == null and resumed == null and loaded.model_provider == null) if (loaded.model) |m| if (catalog.find(configured) != null)
                app.warn("Warning: the session used the model \"{s}\" of a Qoder account, which is not available here. It continues with {s}.", .{ m, configured });
            if (catalog.find(model_key)) |ref| {
                display = ref.model.display_name;
                wire_model = ref.model.id;
            } else {
                // The host can still choose a model, for every request or for all.
                no_model = !controlled;
                // So can the agent that the main conversation is; see below.
                if (no_model and agent_name == null) return app.fail(exit_code.input, "{s}", .{try q.select.invalidModelText(a, catalog, model_key)});
                display = model_key;
                wire_model = model_key;
            }
            const expected_resume_model = resumed orelse loaded.model;
            const should_restore_runtime_config = choice.loaded != null and loaded.runtime_config.hasAnyOverride() and
                (if (expected_resume_model) |rm| std.mem.eql(u8, model_key, rm) else args.model == null);
            custom.init(rt, app.env, .{
                .catalog = catalog,
                .settings = plan.settings,
                .overrides = args.overrides,
                .resumed_model_key = if (should_restore_runtime_config) model_key else null,
                .resumed = if (should_restore_runtime_config) loaded.runtime_config else .{},
            });
            custom.max_attempts = if (args.max_model_request_retries) |r|
                r + 1
            else
                q.retry.normalizeMaxAttempts(plan.settings.get(&.{ "general", "maxAttempts" }));
            provider = custom.provider();
        }
        // For everything but the model.
        var net: q.fetch.HttpClient = undefined;
        net.init(app.gpa, app.io, app.env);
        const test_tools = std.mem.eql(u8, q.util.getenv(app.env, "ZODER_TEST_TOOLS"), "1");
        var host: q.ToolHost = .{ .rt = rt, .data = plan.data, .home = plan.paths.home, .config_dir_name = plan.paths.dir_name };
        if (test_tools) {
            if (std.fmt.parseInt(u64, q.util.trimSpace(q.util.getenv(app.env, "ZODER_TEST_READ_TIMEOUT_MS")), 10)) |ms| {
                if (ms > 0) host.read_timeout_ms = ms;
            } else |_| {}
        }
        var web_fetch: q.web_fetch_tool = .{
            .host = &host,
            .client = &net,
            .allow_loopback = test_tools and std.mem.eql(u8, q.util.getenv(app.env, "ZODER_TEST_WEBFETCH_ALLOW_LOOPBACK"), "1"),
        };
        const task_store_inst: ?*q.task_store.TaskStore = if (q.task_store.tasksEnabled(app.env))
            try q.task_store.TaskStore.init(app.gpa, app.io, plan.data, app.env, choice.id)
        else
            null;
        const goal_path: ?[]const u8 = if (args.no_session_persistence) null else try plan.data.goalFile(a, choice.id);
        const goal_mgr = try q.goal_manager.Manager.init(app.gpa, rt, choice.id, goal_path);
        goal_mgr.applyTestOverrides(app.env);
        // Runs after `while (rt.inflight > 0)` below so no worker can still use
        // `bash.snapshot`; on `leave_now` only deletes the snapshot file non-blockingly.
        var bash_to_clean: ?*q.bash_tool.Bash = null;
        defer if (bash_to_clean) |bp| {
            if (!app.leave_now) bp.deinit() else bp.snapshot.cleanupFile(app.io);
        };
        // Runs before `rt.deinit`: jobs must end while their client and cache exist.
        defer if (!app.leave_now) {
            rt.root_cancel.set();
            while (rt.inflight > 0) rt.pumpOnce();
            goal_mgr.deinit();
            if (task_store_inst) |ts| ts.deinit();
            web_fetch.deinit(app.gpa);
            if (fake == null) custom.deinit();
            net.deinit();
        };

        var registry: q.contracts.Registry = .init(app.gpa);
        defer registry.deinit();
        var inbox: q.inbox = .init(app.gpa);
        defer inbox.deinit();
        var tasks: q.tasks = .{ .rt = rt, .output = undefined, .inbox = &inbox };
        defer if (!app.leave_now) tasks.deinit();
        var bash: q.bash_tool.Bash = .{
            .host = &host,
            .tasks = &tasks,
            .env = try app.childEnv(plan),
            .single_shot_print = args.input_format == .text,
            .started_in_yolo = mode == .bypass_permissions,
        };
        bash_to_clean = &bash;
        q.bash_tool.ShellSnapshot.cleanupStale(a, app.io, plan.data.root);
        bash.applyTestOverrides(app.env, test_tools);
        var monitor = q.monitor_tool.Monitor.initFromEnv(&bash, args.input_format == .text and !(sdk and lines), app.env, test_tools);
        const session_original_cwd: []const u8 = if (loaded.worktree_session) |wt|
            wt.original_cwd
        else if (choice.source == null)
            if (loaded.worktree_pending_exit_state) |wt| wt.original_cwd else plan.cwd
        else
            plan.cwd;
        var workflow_cache = q.workflow_cache.Cache.init(app.gpa);
        defer if (!app.leave_now) workflow_cache.deinit();
        const workflows_enabled = q.workflow_tool.isEnabled(app.env);
        const skills = try q.SkillCatalog.load(app.gpa, app.io, try app.skillOptions(plan, add_dirs, sdk, lines, workflows_enabled, session_original_cwd, &workflow_cache));
        defer if (!app.leave_now) skills.destroy();
        for (skills.warnings) |w| app.warn("[skills] {s}", .{w});
        if (args.debug) for (skills.replaced) |w| app.warn("[skills] {s}", .{w});
        const no_shell = plan.settings.get(&.{ "skills", "disableShellExecution" });
        var skill_body: q.skill_body.Host = .{
            .rt = rt,
            .engine = null,
            .bash = &bash,
            .no_shell = no_shell != null and no_shell.? == .bool and no_shell.?.bool,
            .config_dir_name = plan.paths.dir_name,
            .user_root = plan.paths.user_root,
            .monitor_timeout_ms = monitor.maxTimeoutMs(),
            .catalog = skills,
            .env = app.env,
        };
        var hooks: q.HookEngine = .{ .rt = rt };
        defer if (!app.leave_now) hooks.deinit();
        var task_tools: q.task_list.TaskTools = undefined;
        if (task_store_inst) |ts| task_tools = .{ .store = ts, .hooks = hooks.hooks() };
        var cron_manager = q.cron_manager.Manager.init(rt, plan.cwd, plan.paths.dir_name, lines);
        defer if (!app.leave_now) cron_manager.deinit();
        var cron_tools: q.cron_tool.CronTools = .{ .manager = &cron_manager };
        var goal_tools: q.goal_tools.GoalTools = .{ .rt = rt, .manager = goal_mgr };
        var goal_stop_ctx: GoalStopCtx = .{ .manager = goal_mgr, .tasks = &tasks };
        hooks.system_stop = .{ .ptr = &goal_stop_ctx, .run = GoalStopCtx.run };
        var plan_state = try q.plan.PlanState.init(app.gpa, try plan.data.plansDir(a), q.plan.Phase4Variant.fromEnv(app.env));
        defer if (!app.leave_now) plan_state.deinit();
        try plan_state.restoreFromEntriesWithEvents(a, app.io, loaded.entries, loaded.plan_events, choice.source != null);
        const initial_plan_file: ?[]const u8 = if (mode == .plan) blk: {
            if (choice.source == null and plan_state.slug != null) {
                plan_state.resumeActive();
            } else {
                plan_state.enter();
            }
            break :blk try plan_state.planFilePath(a, app.io);
        } else null;
        const prompt_tool = if (stdio_prompts) null else args.deferred.permission_prompt_tool;
        const has_plan_surface = controlled or prompt_tool != null;
        var plan_tools: q.plan_mode_tool.PlanTools = .{ .rt = rt, .engine = undefined, .plan = &plan_state, .goal = goal_mgr, .warn = .{ .ptr = app, .func = warnText } };
        var skill_tool: q.skill_tool.SkillTool = .{ .catalog = skills, .body = &skill_body, .hooks = &hooks };
        const wt_settings: q.worktree.Settings = try .from(a, plan.settings.get(&.{"worktree"}) orelse .null);
        var worktree_session = try q.worktree_session.WorktreeSession.init(app.gpa, .{
            .rt = rt,
            .host = .{ .io = app.io, .env = app.env, .data_root = plan.data.root, .config_dir_name = plan.paths.dir_name },
            .settings = wt_settings,
            .original_cwd = session_original_cwd,
            .add_dirs = add_dirs,
            .persist_enabled = !args.no_session_persistence,
            .warn = .{ .ptr = app, .func = warnText },
        });
        defer {
            worktree_session.releaseOnShutdown();
            if (!app.leave_now) worktree_session.deinit();
        }

        // The rest follows when everything it needs exists.
        var agents: q.subagent.Agents = undefined;
        agents.sessions = !std.mem.eql(u8, q.util.getenv(app.env, q.subagent.sessions_env), "0");
        agents.messages = agents.sessions and q.send_message.enabled(app.env);
        agents.lean = q.ToolHost.isLeanPrompt(app.env);
        var workflow_host: q.workflow_tool.Host = undefined;
        var background: q.background = undefined;
        var builtin: std.ArrayList(q.contracts.Tool) = .empty;
        if (agents.messages) try builtin.append(a, try q.send_message.tool(a, &background));
        if (q.workflow_tool.isEnabled(app.env)) try builtin.append(a, try workflow_host.tool(a));
        try builtin.appendSlice(a, &.{
            try agents.tool(a),
            try skill_tool.tool(a),
            try bash.tool(a),
            try cron_tools.createTool(a),
            try cron_tools.deleteTool(a),
            try cron_tools.listTool(a),
            try cron_tools.wakeupTool(a),
            try goal_tools.getTool(a),
            try goal_tools.createTool(a),
            try goal_tools.updateTool(a),
            try q.edit_tool.tool(a, &host),
            try q.enter_worktree_tool.tool(a, &worktree_session),
            try q.exit_worktree_tool.tool(a, &worktree_session),
            try q.glob_tool.tool(a, &host),
            try q.grep_tool.tool(a, &host),
            try monitor.tool(a),
            try q.notebook_edit_tool.tool(a, &host),
            try q.read_tool.tool(a, &host),
            try q.task_stop.toolWithData(a, &tasks, if (args.no_session_persistence) null else plan.data),
            try web_fetch.tool(a),
            try q.write_tool.tool(a, &host),
        });
        if (has_plan_surface and !q.permission.planDisabled(plan.settings)) try builtin.appendSlice(a, &.{
            try plan_tools.enterTool(a),
            try plan_tools.exitTool(a),
        });
        if (task_store_inst != null) try builtin.appendSlice(a, &.{
            try task_tools.createTool(a),
            try task_tools.getTool(a),
            try task_tools.listTool(a),
            try task_tools.updateTool(a),
        });
        if (test_tools) try builtin.append(a, try q.stub.tool(a));
        registry.setOwned(.builtin, builtin.items) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Conflict => unreachable, // the registry is empty
        };

        const engine = try q.permission.init(rt, .{
            .settings = plan.settings,
            .home = plan.paths.home,
            .data = plan.data,
            .savable = try app.savable(plan),
            .config_dir_name = plan.paths.dir_name,
            .allowed = args.allowed_tools,
            .disallowed = try std.mem.concat(a, []const u8, &.{ args.disallowed_tools, try app.leftOut(plan, builtin.items) }),
            // The history of a copied session still points at these files.
            .readable = if (choice.source) |id| blk: {
                var src_data = plan.data;
                if (choice.source_project_dir) |pdir| src_data.project = pdir;
                break :blk try a.dupe([]const u8, &.{try src_data.toolResults(a, id)});
            } else &.{},
            .mode = mode,
            .plan_file = initial_plan_file,
            .local = try app.alwaysAllowed(servers),
        });
        defer if (!app.leave_now) engine.deinit();
        plan_tools.engine = engine;
        host.engine = engine;
        engine.shell_profile = bash.shellProfileProvider();
        skill_body.engine = engine;
        if (test_tools) engine.test_recheck_ms = std.fmt.parseInt(u32, q.util.getenv(app.env, "ZODER_TEST_RECHECK_MS"), 10) catch 0;
        const names = try a.alloc([]const u8, builtin.items.len);
        for (names, builtin.items) |*n, t| n.* = t.spec.name;
        for (try engine.warnings(a, names)) |w| app.warn("{s}", .{w});
        // It answers permission questions, so the model must not see it.
        const never_shown: []const []const u8 = if (prompt_tool) |t| try a.dupe([]const u8, &.{t}) else &.{};
        const hidden = try std.mem.concat(a, []const u8, &.{ try engine.hiddenTools(a, names), never_shown });
        const view = try q.contracts.ToolView.mainView(a, &registry, .{ .deny = hidden });

        hooks.session.engine_mode = .{ .ptr = engine, .get = modeOf };
        hooks.session.model = .{ .ptr = @ptrCast(&display), .get = textOf };
        // Also without a file, like QC.
        hooks.session.transcript_path = try plan.data.transcript(a, choice.id);
        hooks.talk = plan.format == .text;
        hooks.env = bash.env;
        hooks.client = &net;
        hooks.provider = provider;
        hooks.warn = .{ .ptr = app, .func = warnText };
        hooks.overflow_dir = try plan.data.toolResults(a, choice.id);
        const hook_problems = try app.configureHooks(plan, &hooks);
        var session_env: q.SessionEnv = .{
            .gpa = app.gpa,
            .root = try std.fmt.allocPrint(a, "{s}/session-env", .{plan.data.root}),
            .session_id = choice.id,
            .inherited = app.inheritedEnv(),
        };
        defer if (!app.leave_now) session_env.deinit();
        q.SessionEnv.cleanUp(app.io, a, session_env.root, null);
        defer q.SessionEnv.cleanUp(app.io, a, session_env.root, choice.id);
        hooks.session_env = &session_env;
        bash.session_env = .{ .ctx = &session_env, .script = sessionScript };
        var executor: q.executor.Executor = .{
            .registry = &registry,
            .hooks = hooks.hooks(),
            .engine = engine,
            .data = plan.data,
            .repeat_limit = q.executor.repeatLimit(app.env),
            .include_hook_events = args.deferred.include_hook_events and plan.format == .@"stream-json",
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
        if (args.deferred.include_hook_events and plan.format == .@"stream-json") hooks.frames = emitter.output();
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
                .names = loaded.names,
            },
            .path = if (args.no_session_persistence) null else try plan.data.transcript(a, choice.id),
            .lock_path = try plan.data.lock(a, choice.id),
            .lock = choice.lock,
            .existing = choice.loaded != null and choice.source == null,
        });
        defer if (!app.leave_now) store.deinit();
        try app.restore(&store, choice.source, loaded.entries, loaded.retained_leaf, loaded.recovery, &scope.recovery);
        try q.resume_session.restoreFiles(&scope.read_state, loaded.entries);

        var sign_in: q.oauth_flow.SignIn = .{
            .rt = rt,
            .manager = undefined,
            .store = try app.oauthStore(plan.data),
            .client = &net,
            .warn = .{ .ptr = app, .func = warnText },
            .callback_port = app.callbackPort(),
            .one_shot = !lines,
        };
        defer if (!app.leave_now) sign_in.deinit();
        const mcp = try q.McpManager.init(rt, .{
            .registry = &registry,
            .client = .{
                .rt = rt,
                .http = &net,
                .child_env = bash.env,
                .cwd = plan.cwd,
                .roots = scope.workspace.write_roots,
                .version = q.version,
                .auth = .{ .ptr = &sign_in, .func = q.oauth_flow.SignIn.sourceFor },
            },
            .host = .{
                .registry = &registry,
                .data = plan.data,
                .secrets = .{ .ptr = &sign_in, .get = q.oauth_flow.SignIn.secrets },
                .is_hidden = .{ .ptr = engine, .check = q.permission.isHiddenToolPtr },
                .max_tokens = app.positive("QODER_CLI_MAX_MCP_OUTPUT_TOKENS"),
                .max_description = app.positive("QODER_MAX_MCP_DESCRIPTION_LENGTH"),
            },
            .selection = try app.mcpSelection(plan),
            .lazy = app.lazyMcp(plan.settings),
            .say = .{ .ptr = app, .func = warnText },
            .sign_in_tool = q.oauth_flow.signInTool,
            .sign_in_ptr = &sign_in,
        });
        defer if (!app.leave_now) mcp.deinit();
        sign_in.manager = mcp;
        mcp.on_scope = .{ .ptr = &sign_in, .func = q.oauth_flow.SignIn.missingRights };
        try mcp.configure(servers);
        worktree_session.bind(scope, &store, mcp, &hooks);
        if (choice.source == null) {
            if (loaded.worktree_session) |wt_state| {
                try worktree_session.restoreOnResume(wt_state);
            } else if (loaded.worktree_pending_exit_state) |pending_state| {
                try worktree_session.settlePendingExit(pending_state);
            }
        } else if (loaded.worktree_session) |wt_state| {
            const attached = q.worktree_session.WorktreeSession.toAttachedForkWorktreeSession(wt_state, choice.id);
            try worktree_session.restoreOnResume(attached);
            if (worktree_session.activeState()) |act| {
                worktree_session.recordState(act, false) catch {};
            }
        }

        const definitions = try app.loadAgents(plan, catalog);
        defer if (!app.leave_now) definitions.destroy();
        definitions.lean = q.ToolHost.isLeanPrompt(app.env);
        // The SDK can still define it.
        const main_agent = if (agent_name) |name| definitions.get(name) else null;
        if (agent_name != null and main_agent == null and args.debug) app.warn("There is no agent type \"{s}\" yet; going on without it.", .{agent_name.?});
        if (main_agent) |d| if (fake == null) if (d.model) |wanted| switch (try q.agent_model.resolve(a, catalog, wanted)) {
            .found => |m| {
                model_key = m.key;
                display = m.display_name;
                wire_model = m.id;
                scope.model_key = m.key;
                no_model = false;
            },
            .missing => return app.fail(exit_code.failure, "Error: {s}\n", .{try q.agent_model.notApplied(a, wanted, d.name)}),
            .ambiguous => |why| return app.fail(exit_code.failure, "Error: {s}\n", .{why}),
        };
        if (no_model) return app.fail(exit_code.input, "{s}", .{try q.select.invalidModelText(a, catalog, model_key)});

        const startup_worktree: ?q.worktree_session.WorktreeSession.StartupRequest = plan.inherited_worktree orelse
            if (args.worktree) |wt_name|
                .{ .create = .{ .raw_name = wt_name, .original_cwd = session_original_cwd } }
            else
                null;
        if (startup_worktree) |wt_req| {
            switch (try worktree_session.applyStartupRequest(a, app.env, wt_req)) {
                .ok => {},
                .err => |msg| {
                    sign_in.close();
                    mcp.close();
                    rt.root_cancel.set();
                    while (rt.inflight > 0) rt.pumpOnce();
                    if (plan.format == .@"stream-json") {
                        const res: q.contracts.TurnResult = .{
                            .outcome = .err,
                            .not_started = true,
                            .err = .{ .kind = .unknown, .message = try std.fmt.allocPrint(a, "API Error: {s}", .{msg}) },
                        };
                        emitter.emit(scope, .{ .result = &res });
                        return exit_code.failure;
                    }
                    return app.fail(exit_code.failure, "{s}\n", .{msg});
                },
            }
        }
        const skill_budget = try app.skillBudget(plan, if (fake == null) try custom.selector.window(a, model_key) else null, wire_model);
        const kept: ?q.paths.DataPaths = if (args.no_session_persistence) null else plan.data;
        const compaction_limits = q.compact.Limits.fromSettings(app.env, plan.settings);
        const configured_language = try q.language.normalize(a, plan.settings.string(&.{"language"}));
        var language_state: q.language.SessionState = .{};
        language_state.restoreFromEntries(loaded.entries, loaded.language_events);
        var agents_md_excludes: std.ArrayList([]const u8) = .empty;
        if (plan.settings.get(&.{"agentsMdExcludes"})) |v| if (v == .array) {
            for (v.array.items) |item| if (item == .string and item.string.len > 0) try agents_md_excludes.append(a, item.string);
        };

        agents = .{
            .rt = rt,
            .svc = &services,
            .registry = definitions,
            .tools = &registry,
            .tasks = &tasks,
            .engine = engine,
            .executor = &executor,
            .skills = skills,
            .skill_budget = skill_budget,
            .mcp = mcp,
            .hooks = &hooks,
            .skill_body = &skill_body,
            .homes = .{
                .rt = rt,
                .host = .{ .io = app.io, .env = app.env, .data_root = plan.data.root, .config_dir_name = plan.paths.dir_name },
                .settings = try .from(a, plan.settings.get(&.{"worktree"}) orelse .null),
                .hooks = &hooks,
                .warn = .{ .ptr = &agents, .func = q.subagent.Agents.warnText },
            },
            .server_env = .{ .all = app.env, .project = try app.projectEnv(plan) },
            .catalog = catalog,
            .env = app.env,
            .data = kept,
            .recorder = .{ .rt = rt, .data = kept, .session_id = choice.id, .warn = .{ .ptr = app, .func = warnText } },
            .home = plan.paths.home,
            .version = q.version,
            .limits = .fromEnv(app.env),
            .compaction = compaction_limits,
            .language = configured_language,
            .sessions = agents.sessions,
            .messages = agents.messages,
            .lean = agents.lean,
            .spec_base = agents.spec_base,
            .spec_dynamic = agents.spec_dynamic,
            .instruction_files = .{
                .user_root = plan.paths.user_root,
                .cwd = session_original_cwd,
                .agents_md_excludes = agents_md_excludes.items,
                .config_dir_name = plan.paths.dir_name,
                .user = readsFrom(args.setting_sources, .user),
                .project = readsFrom(args.setting_sources, .project),
            },
            .warn = .{ .ptr = app, .func = warnText },
        };
        defer if (!app.leave_now) agents.deinit();
        hooks.agent_runner = q.hook_agent.runner(&agents);
        workflow_host = .{
            .rt = rt,
            .agents = &agents,
            .tasks = &tasks,
            .env = app.env,
            .config_dir_name = plan.paths.dir_name,
            .user_root = plan.paths.user_root,
            .allow_project_workflows = readsFrom(args.setting_sources, .project),
            .allow_user_workflows = readsFrom(args.setting_sources, .user),
            .skills = skills,
            .cache = &workflow_cache,
            .transcript_path = if (args.no_session_persistence) null else try plan.data.transcript(a, choice.id),
            .warn = .{ .ptr = app, .func = warnText },
            .test_stall_ms = if (test_tools) (std.fmt.parseInt(u64, q.util.getenv(app.env, "ZODER_TEST_WORKFLOW_STALL_MS"), 10) catch null) else null,
            .spec_short = workflow_host.spec_short,
            .spec_full = workflow_host.spec_full,
        };
        defer if (!app.leave_now) workflow_host.deinit();

        // Ultracode session state: `--reasoning-effort ultracode` enables it
        // directly; `settings.ultracode: true` applies only when no explicit
        // ordinary effort/thinking flag and no stored model effort exist.
        const settings_ultracode = if (plan.settings.get(&.{"ultracode"})) |v| v == .bool and v.bool else false;
        const kw_trigger_enabled = if (plan.settings.get(&.{"workflowKeywordTriggerEnabled"})) |v| (if (v == .bool) v.bool else true) else true;
        var ultracode_enabled = args.ultracode_requested;
        if (!ultracode_enabled and settings_ultracode and !args.has_explicit_ordinary_effort) {
            const effective_prefs = if (fake == null)
                try custom.selector.effectivePreferences(a, model_key)
            else
                try q.providers.preferencesFor(a, plan.settings, model_key);
            if (effective_prefs.effort == null) {
                ultracode_enabled = true;
                if (fake == null) {
                    custom.selector.overrides.preferences.effort = .xhigh;
                }
            }
        }
        var ultracode_state: q.workflow_ultracode.SessionState = .{};
        if (test_tools) {
            if (std.fmt.parseInt(usize, q.util.trimSpace(q.util.getenv(app.env, "ZODER_TEST_ULTRACODE_INTERVAL")), 10)) |n| {
                if (n > 0) ultracode_state.maintenance_interval = n;
            } else |_| {}
        }
        ultracode_state.restoreFromEntries(loaded.entries, loaded.ultra_effort_events);
        skill_tool.fork = q.fork.runner(&agents);
        background.init(&agents, scope);
        defer if (!app.leave_now) background.deinit();

        const style_catalog = try q.output_styles.Catalog.load(
            a,
            app.io,
            try std.fs.path.join(a, &.{ plan.paths.user_root, "output-styles" }),
            try std.fs.path.join(a, &.{ plan.cwd, plan.paths.dir_name, "output-styles" }),
        );
        for (style_catalog.warnings) |w| if (args.debug) app.warn("{s}", .{w});
        const active_style: ?q.prompt.OutputStyle = switch (style_catalog.resolve(q.output_styles.requestedName(args.output_style, plan.settings))) {
            .default => null,
            .style => |s| .{ .name = s.name, .prompt = s.prompt, .keep_coding_instructions = s.keep_coding_instructions },
            .unknown => |name| blk: {
                app.warn("[output-style] Unknown output style \"{s}\"; falling back to default.", .{name});
                break :blk null;
            },
        };
        const style_name = if (active_style) |s| s.name else q.output_styles.default_name;
        const available_styles = try style_catalog.availableNames(a);

        const explore_available = if (definitions.get("Explore")) |d|
            (try q.agent_registry.refusal(a, d, view, try engine.deniedAgents(a))) == null
        else
            false;
        var system: q.prompt.SystemOptions = .{ .custom = override, .append = append, .output_style = active_style, .tools = view, .user_root = plan.paths.user_root, .skills = (try skills.modelVisible(a, true)).len > 0, .explore = explore_available };
        var session: q.headless.Session = undefined;
        // As in QC, only a prompt from the command line gets it.
        const initial = if (main_agent) |d| d.initial_prompt orelse "" else "";
        const asked = try q.attachment.prependPrefix(a, args.prompt orelse "", attachments.prefix);
        session.init(rt, &services, &emitter, scope, .{
            .args = args,
            .initial_prompt = initial,
            .env = app.env,
            .catalog = catalog,
            .selector = if (fake == null) &custom.selector else null,
            .ultracode_enabled = ultracode_enabled,
            .workflow_keyword_trigger_enabled = kw_trigger_enabled,
            .ultracode = &ultracode_state,
            .language = configured_language,
            .language_state = &language_state,
            .user_root = plan.paths.user_root,
            .home = plan.paths.home,
            .config_dir_name = plan.paths.dir_name,
            .agents_md_excludes = agents_md_excludes.items,
            .cwd = session_original_cwd,
            .model_display = display,
            .model_wire = wire_model,
            .output_style = style_name,
            .system = try q.prompt.system(a, system),
            .stderr = app.stderr,
            .engine = engine,
            .plan = &plan_state,
            .goal = goal_mgr,
            .store = &store,
            .worktree_session = &worktree_session,
            .tasks = &tasks,
            .task_store = task_store_inst,
            .cron = &cron_manager,
            .resumed = loaded.entries.len > 0,
            .introduced = for (loaded.entries) |e| {
                if (q.instructions.describesEnvironment(e.message)) break true;
            } else false,
            .custom_title = args.name orelse loaded.custom_title,
            .mcp = mcp,
            .mcp_budget_ms = app.mcpBudget(),
            .registry = &registry,
            .skills = skills,
            .skill_tool = &skill_tool,
            .skill_budget = skill_budget,
            .agents = &agents,
            .background = &background,
            .hidden_tools = never_shown,
            .hooks = &hooks,
            .hook_diagnostics = hook_problems,
            .hooks_incomplete = plan.settings.warnings.len > 0,
            .compaction = compaction_limits,
            .attachments = attachments,
        });
        if (main_agent) |d| {
            try session.becomeAgent(d);
            system.tools = scope.tools;
            system.agent = definitions.texts.prompt(d, scope.tools, &registry);
            session.setSystem(try q.prompt.system(a, system));
        }
        host.touched = .{ .ctx = &session, .func = q.headless.Session.touched };
        host.read_ok = .{ .ctx = &session, .func = q.headless.Session.onRead };
        host.file_changed = .{ .ctx = &hooks, .func = fireFileChanged };
        bash.on_cwd_changed = .{ .ctx = &hooks, .func = fireCwdChanged };
        agents.jit_rules = &session.jit_rules;
        try session.jit_rules.restoreFromEntries(loaded.entries);
        // Only then can another Turn follow.
        if (lines) hooks.rewake = .{ .ptr = &session, .func = q.headless.Session.rewake };
        var fake_manager: q.fake_manager.FakeManager = .{ .rt = rt };
        const with_manager = test_tools and std.mem.eql(u8, q.util.getenv(app.env, "ZODER_TEST_MCP_MANAGER"), "1");
        var control: q.control_session.ControlSession = undefined;
        if (controlled) control.init(&session, &executor, .{
            .sdk = sdk and lines,
            .headless_stream = headless_stream,
            .stdio_prompts = stdio_prompts,
            .home = plan.paths.home,
            .text_prompt = if (lines) null else if (initial.len > 0 and asked.len > 0) try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ initial, asked }) else if (initial.len > 0) initial else asked,
            .agent = agent_name,
            .catalog = catalog,
            .hooks = &hooks,
            .custom = if (fake == null) &custom else null,
            .manager = if (headless_stream) null else if (with_manager) fake_manager.manager() else sign_in.vtable(),
            .fake_manager = with_manager and !headless_stream,
            .oauth_limit_ms = (if (test_tools) std.fmt.parseInt(u64, q.util.getenv(app.env, "ZODER_TEST_OAUTH_LIMIT_MS"), 10) catch null else null) orelse q.OAuth.default_limit_ms,
            .python = std.mem.eql(u8, q.util.getenv(app.env, "QODER_AGENT_SDK_ENTRYPOINT"), "sdk-py"),
            .declared_servers = declared.items,
            .output_style = style_name,
            .available_output_styles = available_styles,
            .prompt = system,
        });
        const code = try session.run();
        worktree_session.releaseOnShutdown();
        q.process.killLingering(app.io);
        q.pdf_tool.cleanupActive(app.io);
        sign_in.close();
        mcp.close();
        // Servers get the time to end that `mcp/stdio.zig` allows, also when the
        // rest of the program is not taken down in order.
        const until = q.util.monoMs(app.io) + @as(i64, if (session.stuck) 500 else mcp_close_ms);
        while (mcp.running() and q.util.monoMs(app.io) < until) {
            const id = try rt.after(50, .{});
            rt.pumpOnce();
            rt.cancelTimer(id);
        }
        if (session.abandoned_reader or session.stuck or host.abandoned_reads.load(.acquire) > 0 or mcp.running() or (controlled and !control.finishInput())) {
            app.leave_now = true;
            return code;
        }
        // Finished Turns free themselves in the next round. Keep shutdown
        // bounded when leaving after a signal so a stalled worker cannot hang.
        rt.root_cancel.set();
        const signalled = code == exit_code.hangup or code == exit_code.canceled or code == exit_code.terminated;
        const drain_until = q.util.monoMs(app.io) + 2_500;
        while (rt.busy()) {
            if (signalled and q.util.monoMs(app.io) >= drain_until) {
                app.leave_now = true;
                return code;
            }
            const id = try rt.after(50, .{});
            rt.pumpOnce();
            rt.cancelTimer(id);
        }
        if (controlled) control.deinit();
        session.deinit();
        return code;
    }

    fn skillOptions(
        app: *App,
        plan: Plan,
        add_dirs: []const []const u8,
        sdk: bool,
        scheduling_enabled: bool,
        workflows_enabled: bool,
        workflow_project_root: []const u8,
        workflow_cache: *q.workflow_cache.Cache,
    ) Error!q.SkillCatalog.LoadOptions {
        const s = plan.settings;
        const Source = q.settings.Source;
        const agents = s.get(&.{ "skills", "loadFromAgentsDirectory" });
        const from = struct {
            fn from(list: ?[]const Source, wanted: Source) bool {
                return std.mem.findScalar(Source, list orelse return true, wanted) != null;
            }
        }.from;
        var layers: std.ArrayList(q.SkillCatalog.LoadOptions.Layer) = .empty;
        for ([_]q.settings.Layer{ .flag, .local, .project, .user }) |l| {
            const v = s.layers.get(l);
            try layers.append(app.arena, .{
                .states = q.json.get(v, "skillOverrides") orelse .null,
                .disabled = q.json.get(q.json.get(v, "skills") orelse .null, "disabled") orelse .null,
            });
        }
        return .{
            .cwd = plan.cwd,
            .config_dir_name = plan.paths.dir_name,
            .user_root = plan.paths.user_root,
            .home = plan.paths.home,
            .add_dirs = add_dirs,
            .project = from(plan.args.setting_sources, .project),
            .user = from(plan.args.setting_sources, .user),
            .agents_dir = if (agents) |v| v != .bool or v.bool else !sdk,
            .builtin = plan.args.deferred.enable_builtin_skills orelse if (plan.args.deferred.disable_builtin_skills) &.{} else null,
            .scheduling_enabled = scheduling_enabled,
            .workflows_enabled = workflows_enabled,
            .workflow_project_root = workflow_project_root,
            .workflow_cache = workflow_cache,
            .overrides = layers.items,
        };
    }

    fn readsFrom(list: ?[]const q.settings.Source, wanted: q.settings.Source) bool {
        return std.mem.findScalar(q.settings.Source, list orelse return true, wanted) != null;
    }

    /// The built-in agents, and those of the user and the project.
    fn loadAgents(app: *App, plan: Plan, catalog: q.providers.Catalog) Error!*q.agent_registry {
        const a = app.arena;
        const r = try q.agent_registry.init(app.gpa, catalog);
        errdefer r.destroy();
        const own = try std.fs.path.join(a, &.{ plan.paths.user_root, "agents" });
        const project = try std.fs.path.join(a, &.{ plan.cwd, plan.paths.dir_name, "agents" });
        try r.load(app.io, .{
            .user = if (readsFrom(plan.args.setting_sources, .user)) own else null,
            .project = if (readsFrom(plan.args.setting_sources, .project) and !std.mem.eql(u8, own, project)) project else null,
            .flag = plan.args.agents,
        });
        for (r.failures.items) |f| app.warn("[agents] {s}: {s}", .{ f.location, f.message });
        return r;
    }

    fn skillBudget(app: *App, plan: Plan, context: ?u32, model: []const u8) Error!q.skill_listing.Budget {
        var out: q.skill_listing.Budget = .{ .columns_per_token = try q.skill_listing.columnsPerToken(app.arena, model) };
        if (context) |n| out.context_tokens = n;
        if (plan.settings.get(&.{"skillListingMaxDescChars"})) |v| if (v == .integer and v.integer > 0) {
            out.max_chars = std.math.lossyCast(usize, v.integer);
        };
        if (plan.settings.get(&.{"skillListingBudgetFraction"})) |v| switch (v) {
            .float => |f| out.fraction = f,
            .integer => |n| out.fraction = @floatFromInt(n),
            else => {},
        };
        return out;
    }

    /// What the files of a project may use: not the keys of model providers.
    fn projectEnv(app: *App, plan: Plan) Error!*const Environ.Map {
        const out = try app.arena.create(Environ.Map);
        out.* = try app.env.clone(app.arena);
        for (try plan.settings.secretNames(app.arena)) |name| _ = out.swapRemove(name);
        return out;
    }

    /// The MCP servers of every source, those inside the SDK host included.
    fn mcpServers(app: *App, plan: Plan) Error![]const q.mcp_config.Server {
        const a = app.arena;
        const s = plan.settings;
        const with_project = if (plan.args.setting_sources) |list| std.mem.findScalar(q.settings.Source, list, .project) != null else true;
        const of = struct {
            fn of(x: q.settings.Settings, layer: q.settings.Layer) q.json.Value {
                return q.json.get(x.expanded.get(layer), "mcpServers") orelse .null;
            }
        }.of;
        const written = struct {
            fn written(x: q.settings.Settings, layer: q.settings.Layer) q.json.Value {
                return q.json.get(x.layers.get(layer), "mcpServers") orelse .null;
            }
        }.written;
        switch (try q.mcp_config.collect(a, app.io, .{
            .user = of(s, .user),
            .project = of(s, .project),
            .local = of(s, .local),
            .flag = of(s, .flag),
            .written = .{ .user = written(s, .user), .project = written(s, .project), .local = written(s, .local), .flag = written(s, .flag) },
            .project_file = if (with_project) try std.fs.path.join(a, &.{ plan.cwd, ".mcp.json" }) else null,
            .environment = q.util.getenv(app.env, "QODER_MCP_CONFIG"),
            .arguments = plan.args.deferred.mcp_config,
            .cwd = plan.cwd,
            .strict = plan.args.deferred.strict_mcp_config,
            .env = app.env,
            .project_env = try app.projectEnv(plan),
        })) {
            .ok => |x| {
                for (x.warnings) |w| app.warn("{s}", .{w});
                return x.servers;
            },
            .fail => |message| return app.fail(exit_code.failure, "{s}\n", .{message}),
        }
    }

    fn mcpSelection(app: *App, plan: Plan) Error!q.mcp_config.Selection {
        const s = plan.settings;
        return .{
            .only = plan.args.deferred.allowed_mcp_server_names,
            .allowed = try app.settingList(s, &.{ "mcp", "allowed" }),
            .excluded = try app.settingList(s, &.{ "mcp", "excluded" }),
            .rejected = try app.settingList(s, &.{ "mcp", "disabledProjectMcpServers" }),
        };
    }

    /// `alwaysAllow` of the servers, as rules.
    fn alwaysAllowed(app: *App, servers: []const q.mcp_config.Server) Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (servers) |s| for (s.always_allow) |t| {
            const full = std.mem.startsWith(u8, t, "mcp__");
            try out.append(app.arena, if (full) try q.mcp_names.rule(app.arena, t) else try q.mcp_names.qualified(app.arena, s.name, t));
        };
        return out.items;
    }

    fn lazyMcp(app: *App, s: q.settings.Settings) bool {
        if (std.mem.eql(u8, q.util.getenv(app.env, "QODER_MCP_LAZY"), "1")) return true;
        const v = s.get(&.{ "mcp", "lazyLoad" }) orelse return true;
        return v != .bool or v.bool;
    }

    fn mcpBudget(app: *App) u64 {
        const raw = q.util.trimSpace(q.util.getenv(app.env, "QODERCLI_MCP_INIT_BUDGET_MS"));
        return @min(std.fmt.parseInt(u64, raw, 10) catch q.McpManager.default_budget_ms, 600_000);
    }

    fn positive(app: *App, name: []const u8) ?usize {
        const n = std.fmt.parseInt(usize, q.util.trimSpace(q.util.getenv(app.env, name)), 10) catch return null;
        return if (n > 0) n else null;
    }

    /// Reads the hooks of every settings file and says what is odd about them.
    fn configureHooks(app: *App, plan: Plan, hooks: *q.HookEngine) Error![]const q.hook_types.Diagnostic {
        const a = app.arena;
        const s = plan.settings;
        const fast = s.get(&.{ "hooksConfig", "headlessFastMode" });
        if (plan.args.deferred.headless_fast_hooks or truthy(q.util.getenv(app.env, "QODER_HEADLESS_FAST_HOOKS")) or (fast != null and fast.? == .bool and fast.?.bool)) {
            hooks.enabled = false;
            app.warn("[hooks] Headless fast hook mode enabled; user hooks are disabled for this headless session.", .{});
        }
        if (q.json.boolean(s.merged, "disableAllHooks")) hooks.enabled = false;
        if (s.get(&.{ "hooksConfig", "enabled" })) |v| if (v == .bool and !v.bool) {
            hooks.enabled = false;
        };
        const allowed_urls = try resolveAllowedHttpHookUrls(a, s);
        for (allowed_urls.warnings) |w| app.warn("{s}", .{w});
        hooks.allowed_urls = allowed_urls.urls;

        var loaded: q.hook_config.Loaded = .{};
        for ([_]q.settings.Layer{ .project, .local, .user, .flag }, [_]q.hook_types.Source{ .project, .local, .user, .flag }) |layer, source| {
            const before = loaded.hooks.items.len;
            const diag_before = loaded.diagnostics.items.len;
            const late_before = loaded.late.items.len;
            try q.hook_config.read(a, &loaded, q.json.get(s.layers.get(layer), "hooks") orelse .null, source);
            const origin = try hookOrigin(a, layer, s.layer_files.get(layer));
            for (loaded.diagnostics.items[diag_before..]) |*d| d.origin = origin;
            for (loaded.late.items[late_before..]) |*d| d.origin = origin;
            const count = loaded.hooks.items.len - before;
            if (count > 0 and hooks.enabled and (layer == .project or layer == .local)) app.warn("[hooks] running {d} hook{s} from {t} settings", .{ count, if (count == 1) "" else "s", layer });
        }
        try hooks.add(loaded.hooks.items);
        if (plan.args.debug and loaded.unfired.items.len > 0 and hooks.enabled) app.warn("[hooks] zoder never raises these events, their hooks will not run: {s}", .{try std.mem.join(a, ", ", loaded.unfired.items)});
        for (loaded.diagnostics.items) |d| app.warnHookDiagnostic(d);
        for (loaded.late.items) |d| app.warnHookDiagnostic(d);
        for (loaded.hooks.items) |h| {
            const m = try q.hook_matcher.matches(a, h.event, h.matcher, "x");
            if (m.unsupported) try loaded.diagnostics.append(a, .{ .event = @tagName(h.event), .field = "matcher", .message = "The pattern uses features this program does not support; the hook runs for every tool." });
        }
        try loaded.diagnostics.appendSlice(a, loaded.late.items);
        return loaded.diagnostics.items;
    }

    fn hookOrigin(a: Allocator, layer: q.settings.Layer, file: ?[]const u8) Error![]const u8 {
        if (file) |path| {
            if (std.mem.eql(u8, path, "--settings")) return "--settings";
            return std.fmt.allocPrint(a, "{t} settings ({s})", .{ layer, path });
        }
        return std.fmt.allocPrint(a, "{t} settings", .{layer});
    }

    fn warnHookDiagnostic(app: *App, d: q.hook_types.Diagnostic) void {
        const event = d.event orelse if (d.field) |f| (if (std.mem.startsWith(u8, f, "hooks.")) f["hooks.".len..] else f) else "unknown";
        const where = d.origin orelse "settings";
        app.warn("[hooks] Failed to load {s} hook from {s}: {s}", .{ event, where, d.message });
    }

    fn truthy(s: []const u8) bool {
        for ([_][]const u8{ "1", "true", "yes", "on" }) |x| if (std.ascii.eqlIgnoreCase(q.util.trimSpace(s), x)) return true;
        return false;
    }

    /// `export` lines that the program that started this one wants commands
    /// to see.
    fn inheritedEnv(app: *App) []const u8 {
        const file = q.util.getenv(app.env, "QODER_ENV_FILE");
        return if (file.len > 0) q.util.readFile(app.arena, app.io, file, 1 << 20) orelse "" else "";
    }

    fn sessionScript(ptr: *anyopaque, session_id: []const u8) ?[]const u8 {
        const s: *q.SessionEnv = @ptrCast(@alignCast(ptr));
        return s.script(session_id);
    }

    fn textOf(ptr: *const anyopaque) []const u8 {
        const s: *const []const u8 = @ptrCast(@alignCast(ptr));
        return s.*;
    }

    fn warnText(ptr: *anyopaque, text: []const u8) void {
        const app: *App = @ptrCast(@alignCast(ptr));
        app.warn("{s}", .{text});
    }

    fn modeOf(ptr: *const anyopaque, scope: *const q.contracts.Scope) q.contracts.PermissionMode {
        const engine: *const q.permission = @ptrCast(@alignCast(ptr));
        return engine.effectiveMode(scope);
    }

    /// Puts an earlier conversation into the log; one from another session
    /// gets new ids and is written.
    fn restore(
        app: *App,
        store: *q.store.Store,
        source: ?[]const u8,
        entries: []const q.contracts.Entry,
        retained_leaf: ?q.contracts.Uuid,
        loaded_recovery: q.contracts.RequestRecovery,
        scope_recovery: *q.contracts.RequestRecovery,
    ) Error!void {
        if (source == null) {
            for (entries) |e| try store.restore(e);
            if (retained_leaf) |leaf| {
                const last_uuid: ?q.contracts.Uuid = if (entries.len > 0) entries[entries.len - 1].uuid else null;
                if (last_uuid == null or !std.mem.eql(u8, &last_uuid.?, &leaf)) {
                    try store.restore(.{
                        .uuid = leaf,
                        .parent = last_uuid,
                        .timestamp_ms = 0,
                        .message = .{ .role = .user, .blocks = &.{} },
                        .meta = .{ .kind = .link_anchor },
                    });
                }
            }
            scope_recovery.* = loaded_recovery;
            return;
        }
        store.copying_from = source;
        defer store.copying_from = null;
        var parent: ?q.contracts.Uuid = null;
        var mapped_strip_images: ?q.contracts.Uuid = null;
        for (entries) |e| {
            var copy = e;
            copy.uuid = q.ids.newUuid(app.io);
            copy.parent = parent;
            parent = copy.uuid;
            if (loaded_recovery.strip_images_through) |through| if (std.mem.eql(u8, &e.uuid, &through)) {
                mapped_strip_images = copy.uuid;
            };
            try store.copy(copy, e.uuid);
        }
        if (mapped_strip_images) |through| {
            scope_recovery.strip_images_through = through;
            const l = store.log();
            if (l.vtable.record_recovery) |f| try f(l.ptr, "strip_images", through);
        }
    }

    fn loadFake(app: *App, file: []const u8, model: ?[]const u8) Error!q.fake.FakeProvider {
        const text = Io.Dir.cwd().readFileAlloc(app.io, file, app.arena, .limited(max_fake_file_bytes)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return app.fail(1, "Error: cannot read fake responses {s}: {t}\n", .{ file, e }),
        };
        const delay = std.fmt.parseInt(u64, q.util.getenv(app.env, "QODER_FAKE_STREAM_DELAY_MS"), 10) catch null;
        var fake = q.fake.FakeProvider.init(app.arena, text, model, delay) catch |e| return app.badFake(e, file);
        const routes = q.util.getenv(app.env, q.fake.routes_env);
        if (routes.len == 0) return fake;
        const v = q.json.parseOrNull(app.arena, routes) orelse .null;
        if (v != .object) return app.fail(1, "Error: {s} is not a JSON object\n", .{q.fake.routes_env});
        for (v.object.keys(), v.object.values()) |key, x| {
            const name = if (x == .string) x.string else "";
            const own = q.util.readFile(app.arena, app.io, name, max_fake_file_bytes) orelse return app.fail(1, "Error: cannot read fake responses {s}\n", .{name});
            fake.route(app.arena, key, own) catch |e| return app.badFake(e, name);
        }
        return fake;
    }

    fn badFake(app: *App, e: q.fake.FakeProvider.Error, file: []const u8) Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidResponses => app.fail(1, "Error: {s} is not a list of JSON responses\n", .{file}),
        };
    }
};

fn fireFileChanged(ctx: *anyopaque, scope: *q.contracts.Scope, path: []const u8, event: []const u8) void {
    const h: *q.HookEngine = @ptrCast(@alignCast(ctx));
    h.fireFileChanged(scope, path, event);
}

fn fireCwdChanged(ctx: *anyopaque, scope: *q.contracts.Scope, old_cwd: []const u8, new_cwd: []const u8) void {
    const h: *q.HookEngine = @ptrCast(@alignCast(ctx));
    h.fireCwdChanged(scope, old_cwd, new_cwd);
}

const AllowedHttpHookUrls = struct {
    urls: ?[]const []const u8,
    warnings: []const []const u8,
};

fn resolveAllowedHttpHookUrls(a: Allocator, s: q.settings.Settings) Allocator.Error!AllowedHttpHookUrls {
    var warns: std.ArrayList([]const u8) = .empty;
    for ([_]q.settings.Layer{ .user, .project, .local, .flag }) |layer| {
        const raw = q.json.get(s.expanded.get(layer), "allowedHttpHookUrls") orelse continue;
        if (raw != .array) {
            try warns.append(a, try std.fmt.allocPrint(a, "Ignoring invalid allowedHttpHookUrls in {s} settings: expected an array of URL patterns.", .{@tagName(layer)}));
        }
    }
    const v = s.get(&.{"allowedHttpHookUrls"}) orelse return .{ .urls = null, .warnings = warns.items };
    if (v != .array) return .{ .urls = null, .warnings = warns.items };
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |x| if (x == .string) try out.append(a, x.string);
    return .{ .urls = out.items, .warnings = warns.items };
}

const GoalStopCtx = struct {
    manager: *q.goal_manager.Manager,
    tasks: *const q.tasks,

    fn run(ptr: *anyopaque, a: Allocator) Allocator.Error!q.hook_output.Effect {
        const ctx: *GoalStopCtx = @ptrCast(@alignCast(ptr));
        const d = try ctx.manager.goalLoopStopHook(a, ctx.tasks);
        return .{
            .outcome = .{
                .ran = true,
                .decision = if (d.allow) .allow else .deny,
                .reason = d.reason,
                .model_injection = d.model_injection,
                .goal_continuation = d.from_goal,
            },
        };
    }
};

test "allowedHttpHookUrls resolution matches QC allowlist semantics" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mk = struct {
        fn mk(alloc: Allocator, raw: []const u8) !q.settings.Settings {
            const parsed = try q.json.parse(alloc, raw);
            var expanded = std.EnumArray(q.settings.Layer, q.json.Value).initFill(q.json.emptyObject());
            expanded.set(.user, parsed);
            return .{
                .merged = parsed,
                .layers = .initFill(q.json.emptyObject()),
                .expanded = expanded,
                .warnings = &.{},
            };
        }
    }.mk;

    // Omitted -> null (allows all HTTP/HTTPS URLs) with no warnings.
    const absent = try resolveAllowedHttpHookUrls(a, try mk(a, "{}"));
    try std.testing.expect(absent.urls == null);
    try std.testing.expectEqual(@as(usize, 0), absent.warnings.len);
    try std.testing.expect(try q.hook_http.problem(a, "http://127.0.0.1:8080/hook", absent.urls) == null);

    // Non-array -> null (same as QC after recoverable validation) and emits a warning.
    for ([_][]const u8{
        "{\"allowedHttpHookUrls\":\"http://127.0.0.1:*\"}",
        "{\"allowedHttpHookUrls\":null}",
        "{\"allowedHttpHookUrls\":123}",
        "{\"allowedHttpHookUrls\":{}}",
    }) |raw| {
        const bad = try resolveAllowedHttpHookUrls(a, try mk(a, raw));
        try std.testing.expect(bad.urls == null);
        try std.testing.expectEqual(@as(usize, 1), bad.warnings.len);
        try std.testing.expect(std.mem.find(u8, bad.warnings[0], "Ignoring invalid allowedHttpHookUrls in user settings") != null);
        try std.testing.expect(try q.hook_http.problem(a, "http://127.0.0.1:8080/hook", bad.urls) == null);
    }

    // Empty list [] -> blocks every HTTP hook.
    const empty = try resolveAllowedHttpHookUrls(a, try mk(a, "{\"allowedHttpHookUrls\":[]}"));
    try std.testing.expectEqual(@as(usize, 0), empty.warnings.len);
    try std.testing.expectEqual(@as(usize, 0), empty.urls.?.len);
    const blocked = (try q.hook_http.problem(a, "http://127.0.0.1:8080/hook", empty.urls)).?;
    try std.testing.expect(std.mem.startsWith(u8, blocked, "HTTP hook blocked: "));

    // Array with non-string items only -> empty slice (matches QC pruning non-strings to []).
    const non_strings = try resolveAllowedHttpHookUrls(a, try mk(a, "{\"allowedHttpHookUrls\":[123,null]}"));
    try std.testing.expectEqual(@as(usize, 0), non_strings.urls.?.len);
    try std.testing.expect(try q.hook_http.problem(a, "http://127.0.0.1:8080/hook", non_strings.urls) != null);

    // Mixed valid strings and non-strings -> keeps string patterns.
    const mixed = try resolveAllowedHttpHookUrls(a, try mk(a, "{\"allowedHttpHookUrls\":[\"http://127.0.0.1:8080/*\",123]}"));
    try std.testing.expectEqual(@as(usize, 1), mixed.urls.?.len);
    try std.testing.expect(try q.hook_http.problem(a, "http://127.0.0.1:8080/hook", mixed.urls) == null);
    try std.testing.expect(try q.hook_http.problem(a, "http://127.0.0.1:9090/hook", mixed.urls) != null);
}
