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
        try q.env.loadDotEnv(a, app.io, app.env, project_dir, paths.user_root);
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
            .diagnostic = &diagnostic,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidFlag => return app.fail(1, "{s}\n", .{diagnostic}),
        };
        for (settings.warnings) |w| app.warn("{s}", .{w});

        const format = args.output_format orelse blk: {
            const name = settings.string(&.{ "output", "format" }) orelse break :blk .text;
            break :blk std.meta.stringToEnum(q.args.OutputFormat, name) orelse .text;
        };
        if (q.headless.incompatibility(args, format)) |message| return app.fail(1, "{s}\n", .{message});

        if (args.proxy) |url| for ([_][]const u8{ "http_proxy", "https_proxy" }) |name| try app.env.put(name, url);
        return app.runSession(.{ .args = args, .settings = settings, .format = format, .cwd = cwd, .paths = paths });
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
        var dir = Io.Dir.cwd().openDir(app.io, wanted, .{}) catch |e| return app.fail(1, "Error: cannot use working directory {s}: {t}\n", .{ wanted, e });
        defer dir.close(app.io);
        return Io.Dir.cwd().realPathFileAlloc(app.io, wanted, app.arena) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => wanted,
        };
    }

    fn textOrFile(app: *App, text: ?[]const u8, file: ?[]const u8, cwd: []const u8) Error!?[]const u8 {
        const name = file orelse return text;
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
    };

    fn runSession(app: *App, plan: Plan) Error!u8 {
        const a = app.arena;
        const args = plan.args;
        const override = try app.textOrFile(args.system_prompt, args.system_prompt_file, plan.cwd);
        const append = try app.textOrFile(args.append_system_prompt, args.append_system_prompt_file, plan.cwd);

        const rt = try q.Runtime.init(app.gpa, app.io, .{ .env = app.env });
        defer if (!app.leave_now) rt.deinit();

        var fake: ?q.fake.FakeProvider = if (args.fake_responses) |file| try app.loadFake(file, args.model) else null;
        var custom: q.custom.CustomProvider = undefined;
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
            const catalog = try q.providers.load(a, app.env, plan.settings, &warnings);
            for (warnings.items) |w| app.warn("{s}", .{w});
            model_key = args.model orelse plan.settings.string(&.{ "model", "name" }) orelse "";
            const ref = catalog.find(model_key) orelse
                return app.fail(exit_code.input, "{s}", .{try q.select.invalidModelText(a, catalog, model_key)});
            display = ref.model.display_name;
            wire_model = ref.model.id;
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
        if (std.mem.eql(u8, q.util.getenv(app.env, "QODERCLI_ZIG_TEST_TOOLS"), "1")) {
            registry.setOwned(.builtin, &.{try q.stub.tool(a)}) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Conflict => unreachable, // the registry is empty
            };
        }
        const view = try q.contracts.ToolView.mainView(a, &registry, .{});
        var hooks: q.HookEngine = .{ .rt = rt };
        var executor: q.executor.Executor = .{ .registry = &registry, .hooks = hooks.hooks() };
        var emitter: q.Emitter = .{
            .rt = rt,
            .writer = app.stdout,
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
        const fresh = q.ids.newUuid(app.io);
        const scope = try q.Scope.create(rt, .{
            .session_id = args.session_id orelse &fresh,
            .model_key = model_key,
            .max_turns = args.max_turns orelse q.Scope.default_max_turns,
            .cwd = plan.cwd,
            .permission_mode = if (args.deferred.permission_mode) |m| std.meta.stringToEnum(q.contracts.PermissionMode, m).? else .default, // validated by `args`
            .tools = view,
        });
        defer if (!app.leave_now) scope.release();

        var session: q.headless.Session = undefined;
        session.init(rt, &services, &emitter, scope, .{
            .args = args,
            .env = app.env,
            .user_root = plan.paths.user_root,
            .cwd = plan.cwd,
            .model_display = display,
            .model_wire = wire_model,
            .system = try q.prompt.system(a, .{ .override = override, .append = append, .tools = view, .user_root = plan.paths.user_root }),
            .stderr = app.stderr,
        });
        const code = try session.run();
        if (session.abandoned_reader) {
            app.leave_now = true;
            return code;
        }
        // Finished Turns free themselves in the next round.
        rt.root_cancel.set();
        while (rt.busy()) rt.pumpOnce();
        session.deinit();
        return code;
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
