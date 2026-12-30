//! The session behind the SDK control protocol. The host drives it with
//! control requests and user messages; Turns run through `headless.Session`.
//!
//! Turns are started only from `run`, at the bottom of the stack. Lines from
//! the host arrive as continuations, also while a Turn runs, and only change
//! state or answer at once.

const std = @import("std");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const time = @import("../base/time.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const providers = @import("../config/providers.zig");
const Engine = @import("../permission/Engine.zig");
const Executor = @import("../tools/executor.zig").Executor;
const Control = @import("../protocol/Control.zig");
const InputQueue = @import("../protocol/InputQueue.zig");
const Pending = @import("../protocol/Pending.zig");
const StdioAsker = @import("../protocol/StdioAsker.zig");
const envelope = @import("../protocol/envelope.zig");
const HookEngine = @import("../hooks/Engine.zig");
const McpClient = @import("../mcp/Client.zig");
const McpManager = @import("../mcp/Manager.zig");
const mcp_config = @import("../mcp/config.zig");
const listing = @import("../skills/listing.zig");
const sdk_mcp = @import("../protocol/sdk_mcp.zig");
const auth = @import("../mcp/auth.zig");
const OAuth = @import("../protocol/OAuth.zig");
const Policy = @import("../protocol/policy.zig").Policy;
const CustomProvider = @import("../model/custom.zig").CustomProvider;
const headless = @import("headless.zig");
const input = @import("input.zig");
const prompt = @import("../agent/prompt.zig");
const agent_model = @import("../agent/model.zig");
const agent_registry = @import("../agent/registry.zig");
const goal_types = @import("../goal/types.zig");
const goal_templates = @import("../goal/templates.zig");
const goal_manager = @import("../goal/Manager.zig");
const exit_code = @import("exit_code.zig");
const Allocator = std.mem.Allocator;

/// What this program really does; also in `init` frames.
pub const capabilities = [_][]const u8{
    "interrupt_receipt_v1",
    "interrupt_cancel_queued_v1",
    "msg_lifecycle_v1",
    "goal_v1",
    "goal_max_turns_v1",
    "goal_max_turns_unlimited_v1",
    "goal_resume_v1",
};
/// Capabilities supported by plain `--input-format stream-json` without an SDK host.
pub const headless_capabilities = [_][]const u8{ "interrupt_receipt_v1", "interrupt_cancel_queued_v1" };

/// Of a tool result that is too large for a hook request.
const hook_preview_bytes = 32_768;
const closing_text = "Session is closing";
const init_required_text = "initialize_required: user message received before successful initialize";

pub const Options = struct {
    /// The host announced itself as an SDK, which must initialize first.
    sdk: bool,
    /// Plain `--input-format stream-json` without an SDK host or stdio prompts.
    headless_stream: bool = false,
    /// The prompt comes from the arguments; stdin carries only replies.
    text_prompt: ?[]const u8 = null,
    /// The host answers permission questions.
    stdio_prompts: bool,
    home: []const u8,
    catalog: providers.Catalog,
    hooks: *HookEngine,
    /// null when the model is a recording.
    custom: ?*CustomProvider,
    /// Signs in to servers, connects them again and switches them off.
    manager: ?auth.Manager = null,
    /// It is a stand-in, whose servers nobody else knows.
    fake_manager: bool = false,
    oauth_limit_ms: u64 = OAuth.default_limit_ms,
    /// The Python SDK, which knows `mcp_oauth_required`.
    python: bool = false,
    /// Servers that `--mcp-config` places inside the SDK.
    declared_servers: []const []const u8 = &.{},
    output_style: []const u8 = "default",
    available_output_styles: []const []const u8 = &.{"default"},
    prompt: prompt.SystemOptions,
    /// `--agent`
    agent: ?[]const u8 = null,
};

pub const ControlSession = struct {
    session: *headless.Session,
    rt: *c.Runtime,
    executor: *Executor,
    o: Options,
    /// Lives as long as the session.
    arena: std.heap.ArenaAllocator,
    control: Control = undefined,
    asker: StdioAsker = undefined,
    policy: ?Policy = null,
    oauth: ?OAuth = null,
    queue: InputQueue,
    phase: enum { awaiting_init, initializing, ready, closing } = .awaiting_init,
    /// Requests that wait for initialization or for the end of the Turn.
    waiting: std.ArrayList(*Request) = .empty,
    init_request: ?*Request = null,
    input_ended: bool = false,
    running: bool = false,
    prepared: bool = false,
    saw_user: bool = false,
    /// Ids of messages that joined the running Turn.
    joined: std.ArrayList([]const u8) = .empty,
    /// Set when the input broke; the session ends with this error.
    broken: ?[]const u8 = null,
    /// Set by `set_goal` / `resume_goal` when the session should start a kickoff turn once idle.
    pending_goal_kickoff: bool = false,
    /// Agents of the host that cannot be used.
    agents_failed: []const agent_registry.Failure = &.{},
    /// Monotonic generation for in-flight `set_model` hook transitions.
    model_switch_gen: u64 = 0,

    const Request = struct {
        arena: std.heap.ArenaAllocator,
        id: []const u8,
        name: []const u8,
        body: json.Value,

        fn create(gpa: Allocator, r: envelope.Request) Allocator.Error!*Request {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            const x = try a.create(Request);
            const id = try a.dupe(u8, r.id);
            const name = try a.dupe(u8, r.name);
            const body = try json.clone(a, r.body);
            x.* = .{ .arena = arena, .id = id, .name = name, .body = body };
            return x;
        }
        fn destroy(x: *Request) void {
            var arena = x.arena; // holds `x` itself
            arena.deinit();
        }
    };

    pub fn init(s: *ControlSession, session: *headless.Session, executor: *Executor, o: Options) void {
        s.* = .{
            .session = session,
            .rt = session.rt,
            .executor = executor,
            .o = o,
            .arena = .init(session.rt.gpa),
            .queue = .init(session.rt.gpa),
        };
        s.control.init(s.rt, session.emitter, .{ .ptr = s, .func = onEvent });
        s.control.replies_only = o.text_prompt != null;
        s.control.headless_stream = o.headless_stream;
        s.asker = .{ .control = &s.control, .registry = executor.registry, .home = o.home, .warn = .{ .ptr = s, .func = warn } };
        if (!o.headless_stream) {
            o.hooks.caller = .{ .ptr = s, .call = callHook };
            o.hooks.warn = .{ .ptr = s, .func = warn };
            session.o.mcp.o.client.bridge = sdk_mcp.bridge(&s.control);
            if (o.text_prompt == null) if (session.o.goal) |g| g.setEventListener(.{ .ptr = s, .on_event = onGoalEvent });
        }
        o.hooks.session.model = .{ .ptr = s, .get = modelName };
        if (o.stdio_prompts) executor.asker = s.asker.asker();
        session.o.tasks.main_input = s.queue.mainInput();
        session.o.capabilities = if (o.headless_stream) &headless_capabilities else &capabilities;
        if (o.headless_stream) s.phase = .ready;
        session.driver = .{ .ptr = s, .run = run, .waiting = hasInput, .next = next, .drain = drain, .announced = announced, .finishing = finishing };
        s.rt.on_cancel = .{ .ctx = s, .func = onCancel };
        if (o.manager) |m| {
            s.oauth = .{ .control = &s.control, .manager = m, .limit_ms = o.oauth_limit_ms, .may_push = o.python };
            s.oauth.?.start();
        }
    }

    /// Only after `session.run` returned and the runtime is idle.
    pub fn deinit(s: *ControlSession) void {
        if (s.session.o.goal) |g| g.setEventListener(null);
        s.rt.on_cancel = null;
        if (s.o.custom) |p| p.policy = null;
        if (s.policy) |*p| p.deinit();
        if (s.oauth) |*x| x.deinit();
        for (s.waiting.items) |r| r.destroy();
        s.waiting.deinit(s.rt.gpa);
        if (s.init_request) |r| r.destroy();
        s.clearJoined();
        s.joined.deinit(s.rt.gpa);
        s.queue.deinit();
        s.control.deinit();
        s.arena.deinit();
    }

    fn warn(ptr: *anyopaque, text: []const u8) void {
        from(ptr).session.say("{s}", .{text});
    }

    fn from(ptr: *anyopaque) *ControlSession {
        return @ptrCast(@alignCast(ptr));
    }

    // ---- main loop ----------------------------------------------------------

    fn run(ptr: *anyopaque) error{OutOfMemory}!void {
        const s = from(ptr);
        defer s.shutDown();
        s.control.start(.stdin()) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoThread => {
                s.session.say("Error: cannot start the input thread.", .{});
                s.session.fatal = exit_code.failure;
                return;
            },
        };
        if (!s.o.headless_stream) {
            try s.session.prepare();
            s.prepared = true;
        }
        if (s.o.text_prompt) |text| {
            s.phase = .ready;
            const blocks = [_]types.Block{.{ .text = .{ .text = text } }};
            _ = try s.queue.push(.{ .blocks = &blocks });
        }
        while (!s.rt.root_cancel.requested() and s.phase != .closing) {
            if (s.init_request) |r| {
                s.init_request = null;
                defer r.destroy();
                try s.initialize(r);
            } else if (s.phase == .ready and s.waiting.items.len > 0) {
                const r = s.waiting.orderedRemove(0);
                defer r.destroy();
                s.handle(r.id, r.name, r.body);
            } else if (s.phase == .ready and hasInput(s)) {
                try next(s);
            } else if (s.phase == .ready and s.pending_goal_kickoff) {
                s.pending_goal_kickoff = false;
                try s.runGoalKickoff();
            } else if (s.input_ended or s.o.text_prompt != null) {
                break;
            } else s.rt.pumpOnce();
        }
        if (s.broken) |text| {
            if (s.o.headless_stream and s.saw_user and !s.prepared) {
                try s.session.prepare();
                s.prepared = true;
                s.session.announce();
                try s.session.begin();
            }
            s.session.silenced = false;
            s.session.reject(text, null);
            s.session.fatal = exit_code.failure;
        }
    }

    fn shutDown(s: *ControlSession) void {
        const ends_now = s.phase == .closing or s.rt.root_cancel.requested();
        if (s.init_request) |r| {
            s.init_request = null;
            s.control.fail(r.id, closing_text, null);
            r.destroy();
        }
        for (s.waiting.items) |r| {
            s.control.fail(r.id, closing_text, null);
            r.destroy();
        }
        s.waiting.clearRetainingCapacity();
        if (s.oauth) |*x| x.stop();
        // After the end of the input, background tasks may still report.
        s.phase = if (ends_now) .closing else .ready;
        if (ends_now) s.dropQueue();
        if (s.o.text_prompt == null or ends_now) s.closeChannel(if (s.input_ended) .channel_closed else .session_end);
        if (ends_now) s.rt.root_cancel.set(); // background tasks end as well
    }

    fn dropQueue(s: *ControlSession) void {
        while (s.queue.pop()) |item| {
            defer item.destroy(s.rt.gpa);
            if (item.input.uuid) |id| s.lifecycle(id, .discarded);
        }
    }

    /// Frees the reader, or reports that the process must leave without that.
    pub fn finishInput(s: *ControlSession) bool {
        return s.control.finish();
    }

    /// Nobody can answer questions any more.
    fn closeChannel(s: *ControlSession, cause: Pending.CancelCause) void {
        s.executor.asker = null;
        s.control.close(cause);
    }

    /// A signal, or the host does not read any more.
    fn onCancel(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        from(ctx.?).closeChannel(.session_end);
    }

    // ---- input --------------------------------------------------------------

    fn onEvent(ptr: *anyopaque, e: Control.Event) void {
        const s = from(ptr);
        switch (e) {
            .end => {
                s.input_ended = true;
                if (s.session.o.cron) |cm| cm.stop();
                s.closeChannel(.channel_closed);
            },
            .broken => |text| {
                s.broken = std.fmt.allocPrint(s.arena.allocator(), "API Error: {s}", .{text}) catch "API Error: invalid_stream_json";
                s.session.silenced = true;
                s.stop();
            },
            .cancelled => |id| {
                s.dropRequest(id);
                if (s.oauth) |*x| x.cancelRequest(id);
            },
            .user => |v| s.receive(v) catch s.outOfMemory(),
            .request => |r| s.request(r) catch s.outOfMemory(),
        }
    }

    fn outOfMemory(s: *ControlSession) void {
        s.session.say("Error: out of memory", .{});
        s.session.fatal = exit_code.failure;
        s.stop();
    }

    /// Ends the session: cancels the Turn and takes no more input.
    fn stop(s: *ControlSession) void {
        s.phase = .closing;
        if (s.session.o.cron) |cm| cm.stop();
        s.closeChannel(.session_end);
        if (s.running) s.session.scope.cancel.set();
    }

    /// The host gave up on a request that has not started; it wants no reply.
    fn dropRequest(s: *ControlSession, id: []const u8) void {
        for (s.waiting.items, 0..) |r, i| if (std.mem.eql(u8, r.id, id)) {
            s.waiting.orderedRemove(i).destroy();
            return;
        };
    }

    fn receive(s: *ControlSession, v: json.Value) Allocator.Error!void {
        if (s.phase == .closing) return;
        if (s.phase == .awaiting_init) {
            if (s.o.sdk) {
                s.session.finish(.{ .outcome = .err, .not_started = true, .terminal = "initialize_required", .err = .{ .kind = .invalid_request, .message = init_required_text } });
                s.session.fatal = exit_code.failure;
                return s.stop();
            }
            s.phase = .ready;
        }
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const content = json.get(json.get(v, "message") orelse return, "content") orelse return;
        var m: InputQueue.UserInput = .{ .blocks = &.{} };
        switch (try input.parseContentWithScratch(a, s.rt.gpa, content)) {
            .skip => return,
            .user => |u| {
                m.blocks = u.blocks;
                m.image_metadata = u.image_metadata;
            },
            .unsupported => |kind| {
                if (s.o.headless_stream) {
                    s.session.say("Invalid stream-json user content block", .{});
                    s.session.fatal = exit_code.input;
                    s.session.silenced = true;
                    return s.stop();
                }
                m.problem = try std.fmt.allocPrint(a, "Unsupported content block type: {s}", .{util.cutUtf8(kind, 64)});
            },
            .image_error => |why| {
                m.problem = why;
                m.image_error = true;
            },
        }
        m.string_content = content == .string;
        const raw_id = util.trimSpace(json.str(v, "uuid"));
        var generated_uuid: ids.Uuid = undefined;
        if (s.o.headless_stream) {
            if (raw_id.len > 0) {
                m.uuid = raw_id;
            } else {
                generated_uuid = ids.newUuid(s.rt.io);
                m.uuid = &generated_uuid;
            }
        } else if (ids.isUuid(raw_id)) {
            m.uuid = raw_id;
        }
        m.priority = std.meta.stringToEnum(InputQueue.Priority, json.str(v, "priority")) orelse .next;
        m.should_query = json.boolOr(v, "shouldQuery", true);
        if (content == .string) {
            if (m.blocks.len > 0 and m.blocks[0] == .text) m.command = std.mem.startsWith(u8, util.trimSpace(m.blocks[0].text.text), "/");
        } else if (content == .array) {
            if (m.blocks.len > 0 and m.blocks[m.blocks.len - 1] == .text and std.mem.startsWith(u8, util.trimSpace(m.blocks[m.blocks.len - 1].text.text), "/")) {
                if (m.priority == .next) m.priority = .later;
            }
            // `/plan` is never injected mid-turn even in array form.
            if (isPlanBlocks(a, m.blocks)) m.command = true;
        }
        s.session.hopeless = false; // reports that wait may be answered again
        s.saw_user = true;
        switch (try s.queue.push(m)) {
            .accepted => if (m.uuid) |uuid| s.lifecycle(uuid, .queued),
            .duplicate => if (s.session.o.args.replay_user_messages) s.replay(a, m) catch {},
            .full => s.session.say("Warning: too many messages are waiting; one was dropped.", .{}),
        }
        if (s.running and m.priority == .now) s.interruptTurn();
    }

    fn isPlanBlocks(a: Allocator, blocks: []const types.Block) bool {
        var buf: std.ArrayList(u8) = .empty;
        for (blocks) |b| if (b == .text) buf.appendSlice(a, b.text.text) catch return false;
        const t = util.trimSpace(buf.items);
        if (t.len < 5) return false;
        if (!std.ascii.eqlIgnoreCase(t[0..5], "/plan")) return false;
        return t.len == 5 or std.ascii.isWhitespace(t[5]);
    }

    fn replay(s: *ControlSession, a: Allocator, m: InputQueue.UserInput) Allocator.Error!void {
        var content = json.emptyArray(a);
        for (m.blocks) |b| try json.push(&content, switch (b) {
            .text => |t| try json.object(a, .{ .type = "text", .text = t.text }),
            .image => |img| try img.toJson(a),
            else => continue,
        });
        const fallback_uuid = ids.newUuid(s.rt.io);
        s.session.emitter.emit(s.session.scope, .{ .user_replay = .{ .content = content, .uuid = m.uuid orelse &fallback_uuid } });
    }

    // ---- turns --------------------------------------------------------------

    fn hasInput(ptr: *anyopaque) bool {
        const s = from(ptr);
        return s.session.ready(&s.queue);
    }

    /// Runs one message to its result.
    fn next(ptr: *anyopaque) error{OutOfMemory}!void {
        const s = from(ptr);
        // The host may have chosen another model since the last failure, but only
        // a message says so.
        if (!hasInput(s)) return;
        s.session.hopeless = false;
        const item = s.queue.pop().?;
        defer item.destroy(s.rt.gpa);
        const m = &item.input;
        defer s.session.o.tasks.retry(); // there is room for another one
        try s.describeServers(s.arena.allocator());
        s.clearJoined();
        s.running = true;
        defer {
            s.running = false;
            // Every job of the Turn has ended by now.
            s.session.scope.cancel.reset();
            s.session.message_uuid = null;
            s.session.replay_string = false;
        }
        // The exit code follows the last result.
        s.session.failed = false;
        s.session.replay_string = m.string_content;
        if (m.origin != null) return s.session.answer(&s.queue, item);
        s.session.message_uuid = m.uuid;
        if (m.problem) |text| {
            if (m.uuid) |id| s.lifecycle(id, .started);
            if (m.image_error) {
                if (s.o.headless_stream) s.session.announce();
                s.session.rejectImage(text);
            } else s.session.reject(text, null);
        } else if (!m.should_query) {
            if (m.uuid) |id| s.lifecycle(id, .started);
            try s.keep(m);
            if (m.uuid) |id| s.lifecycle(id, .completed);
            return;
        } else {
            if (s.o.headless_stream and !s.prepared) {
                try s.session.prepare();
                s.prepared = true;
            }
            try s.session.submitWithImageMeta(m.blocks, m.image_metadata);
        }
        if (m.uuid) |id| s.lifecycle(id, endState(&s.session.result.?));
    }

    /// Adds a message to the history without asking the model.
    fn keep(s: *ControlSession, m: *const InputQueue.UserInput) error{OutOfMemory}!void {
        const log = s.session.o.store.log();
        const now = std.Io.Clock.real.now(s.rt.io).toMilliseconds();
        try log.vtable.append(log.ptr, .{
            .uuid = ids.newUuid(s.rt.io),
            .parent = log.vtable.tip(log.ptr),
            .timestamp_ms = now,
            .message = .{ .role = .user, .blocks = m.blocks },
        });
        if (m.image_metadata.len > 0) {
            var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const meta_blocks = try a.alloc(types.Block, m.image_metadata.len);
            for (meta_blocks, m.image_metadata) |*slot, text| slot.* = .{ .text = .{ .text = text } };
            try log.vtable.append(log.ptr, .{
                .uuid = ids.newUuid(s.rt.io),
                .parent = log.vtable.tip(log.ptr),
                .timestamp_ms = now,
                .message = .{ .role = .user, .blocks = meta_blocks },
                .meta = .{ .synthetic = true },
            });
        }
    }

    fn endState(r: *const c.TurnResult) InputQueue.State {
        return switch (r.outcome) {
            .end_turn, .max_turns => .completed,
            .aborted, .refusal, .err => .cancelled,
        };
    }

    fn announced(ptr: *anyopaque) void {
        const s = from(ptr);
        if (s.session.message_uuid) |id| s.lifecycle(id, .started);
    }

    fn finishing(ptr: *anyopaque, r: *const c.TurnResult) void {
        const s = from(ptr);
        for (s.joined.items) |id| s.emitLifecycle(id, endState(r));
        s.clearJoined();
    }

    fn clearJoined(s: *ControlSession) void {
        for (s.joined.items) |id| s.rt.gpa.free(id);
        s.joined.clearRetainingCapacity();
    }

    fn drain(ptr: *anyopaque, a: Allocator) Allocator.Error![]const c.PendingInput {
        const s = from(ptr);
        const items = try s.queue.drainForStep(a);
        defer for (items) |i| i.destroy(s.rt.gpa);
        var out: std.ArrayList(c.PendingInput) = .empty;
        var started_uuids: std.ArrayList([]const u8) = .empty;
        const with_user = for (items) |i| {
            if (i.input.origin == null) break true;
        } else false;
        if (with_user) if (s.session.o.goal) |g| g.noteHumanInput();
        for (items) |i| {
            const m = &i.input;
            if (m.origin) |from_| {
                try out.append(a, try s.session.admit(a, m.blocks[0].text.text, from_, .{ .mid_turn = true, .with_user = with_user }));
                continue;
            }
            const uuid: ids.Uuid = if (m.uuid) |id| (if (ids.isUuid(id)) id[0..36].* else ids.newUuid(s.rt.io)) else ids.newUuid(s.rt.io);
            const message = try (types.Message{ .role = .user, .blocks = m.blocks }).clone(a);
            try out.append(a, .{ .message = message, .source_uuid = uuid });
            if (m.image_metadata.len > 0) {
                const meta_blocks = try a.alloc(types.Block, m.image_metadata.len);
                for (meta_blocks, m.image_metadata) |*slot, text| slot.* = .{ .text = .{ .text = try a.dupe(u8, text) } };
                try out.append(a, .{ .message = .{ .role = .user, .blocks = meta_blocks }, .synthetic = true });
            }
            var text_buf: std.ArrayList(u8) = .empty;
            for (message.blocks) |b| if (b == .text) try text_buf.appendSlice(a, b.text.text);
            if (text_buf.items.len > 0) {
                var content = json.emptyArray(a);
                try json.push(&content, try json.object(a, .{ .type = "text", .text = text_buf.items }));
                const now_ms = std.Io.Clock.real.now(s.rt.io).toMilliseconds();
                s.session.emitter.emit(s.session.scope, .{ .user_replay = .{
                    .content = content,
                    .uuid = m.uuid orelse &uuid,
                    .timestamp = try time.iso(a, now_ms),
                } });
            }
            if (m.uuid) |id| try started_uuids.append(a, try a.dupe(u8, id));
        }
        for (started_uuids.items) |id| {
            s.emitLifecycle(id, .started);
            try s.joined.append(s.rt.gpa, try s.rt.gpa.dupe(u8, id));
        }
        return out.items;
    }

    fn lifecycle(s: *ControlSession, uuid: []const u8, state: InputQueue.State) void {
        if (s.o.headless_stream) return;
        s.emitLifecycle(uuid, state);
    }

    fn emitLifecycle(s: *ControlSession, uuid: []const u8, state: InputQueue.State) void {
        if (!s.queue.mark(uuid, state)) return;
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const own = ids.newUuid(s.rt.io);
        const frame = json.object(arena.allocator(), .{
            .type = "command_lifecycle",
            .command_uuid = uuid,
            .state = @as([]const u8, @tagName(state)),
            .uuid = @as([]const u8, &own),
            .session_id = s.session.scope.session_id,
        }) catch return;
        s.session.emitter.emit(s.session.scope, .{ .raw = frame });
    }

    /// Cancels the main agent, its foreground children, running workflows, and what they asked.
    fn interruptTurn(s: *ControlSession) void {
        s.control.pending.cancelOwned(s.session.scope, .interrupted);
        s.session.o.tasks.stopWorkflows(.user_stop);
        if (s.running) s.session.scope.cancel.set();
    }

    // ---- requests -----------------------------------------------------------

    const Known = enum {
        initialize,
        end_session,
        interrupt,
        cancel_async_message,
        set_goal,
        set_goal_max_turns,
        get_goal,
        resume_goal,
        clear_goal,
        set_model,
        set_permission_mode,
        mcp_status,
        mcp_set_servers,
        stop_task,
        get_models,
    };

    fn request(s: *ControlSession, r: envelope.Request) Allocator.Error!void {
        if (s.phase == .closing) return s.control.fail(r.id, closing_text, null);
        if (s.o.headless_stream) {
            const known = std.meta.stringToEnum(Known, r.name) orelse return s.control.unsupportedSubtype(r.id, r.name);
            switch (known) {
                .interrupt, .set_model, .set_permission_mode, .cancel_async_message => {},
                else => return s.control.unsupportedSubtype(r.id, r.name),
            }
            return s.handle(r.id, r.name, r.body);
        }
        if (s.oauth != null and std.meta.stringToEnum(OAuth.Name, r.name) != null) {
            if (s.phase != .ready) return s.postpone(r);
            return s.handle(r.id, r.name, r.body);
        }
        const known = std.meta.stringToEnum(Known, r.name) orelse return s.control.unsupported(r.id, r.name);
        switch (known) {
            .initialize => {
                // Without an SDK, a message has already started the session.
                if (s.phase != .awaiting_init or s.init_request != null) return s.control.fail(r.id, "Already initialized", null);
                s.phase = .initializing;
                s.init_request = try .create(s.rt.gpa, r);
                return;
            },
            .end_session, .interrupt => {},
            // The tools must not change under a running request.
            .mcp_set_servers => if (s.running or s.phase != .ready) return s.postpone(r),
            else => if (s.phase != .ready) return s.postpone(r),
        }
        s.handle(r.id, r.name, r.body);
    }

    fn postpone(s: *ControlSession, r: envelope.Request) Allocator.Error!void {
        const x: *Request = try .create(s.rt.gpa, r);
        errdefer x.destroy();
        try s.waiting.append(s.rt.gpa, x);
    }

    /// Answers a request that may run now.
    fn handle(s: *ControlSession, id: []const u8, name: []const u8, body: json.Value) void {
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (std.meta.stringToEnum(OAuth.Name, name)) |x|
            return s.oauth.?.handle(id, x, body) catch s.control.fail(id, "Out of memory", null);
        s.answer(a, id, std.meta.stringToEnum(Known, name).?, body) catch s.control.fail(id, "Out of memory", null);
    }

    fn answer(s: *ControlSession, a: Allocator, id: []const u8, known: Known, body: json.Value) Allocator.Error!void {
        const k = &s.control;
        switch (known) {
            .initialize => unreachable, // `request` keeps it for the main loop
            .end_session => {
                k.reply(id, null);
                s.stop();
            },
            .interrupt => {
                s.interruptTurn();
                const waiting = try s.queue.uuids(a);
                const cancel_queued = json.boolean(body, "cancel_queued") or json.boolean(body, "cancelQueued");
                if (!cancel_queued) return k.reply(id, try json.object(a, .{ .still_queued = waiting }));
                s.queue.clearHost();
                for (waiting) |uuid| s.takenBack(uuid);
                k.reply(id, try json.object(a, .{ .still_queued = json.emptyArray(a), .cancelled = waiting }));
            },
            .cancel_async_message => {
                const uuid = util.trimSpace(json.str(body, "message_uuid"));
                if (uuid.len == 0) return k.fail(id, "missing message_uuid", null);
                const removed = s.queue.removeByUuid(uuid);
                if (removed) s.takenBack(uuid);
                k.reply(id, try json.object(a, .{ .cancelled = removed }));
            },
            .set_goal => try s.handleSetGoal(a, id, body),
            .set_goal_max_turns => try s.handleSetGoalMaxTurns(a, id, body),
            .get_goal => try s.handleGetGoal(a, id),
            .resume_goal => try s.handleResumeGoal(a, id),
            .clear_goal => try s.handleClearGoal(a, id),
            .set_model => try s.handleSetModel(a, id, body),
            .set_permission_mode => {
                const raw = util.trimSpace(json.str(body, "mode"));
                if (raw.len == 0) return k.fail(id, "missing mode", null);
                const preserve_plan = json.boolean(body, "preservePlanMode") or json.boolean(body, "preserve_plan_mode");
                if (preserve_plan and s.session.o.engine.effectiveMode(s.session.scope) == .plan) {
                    return k.reply(id, null);
                }
                if (try s.setMode(a, raw)) |problem| return k.fail(id, problem, null);
                k.reply(id, null);
            },
            .mcp_status => k.reply(id, try json.object(a, .{ .servers = try s.serverStatus(a) })),
            .mcp_set_servers => try s.setServers(a, id, body),
            .stop_task => {
                const task = json.str(body, "task_id");
                if (task.len == 0) return k.fail(id, "missing task_id", null);
                // A task that is gone or finished counts as stopped. The frames
                // about the others follow the answer.
                k.reply(id, null);
                _ = s.session.o.tasks.stop(task, null, .sdk_stop) catch {};
            },
            .get_models => k.reply(id, try json.object(a, .{ .models = try s.models(a) })),
        }
    }

    /// A message left the queue before anything was kept of it, so the host
    /// may send it again.
    fn takenBack(s: *ControlSession, uuid: []const u8) void {
        s.lifecycle(uuid, .cancelled);
        s.queue.forget(uuid);
    }

    // ---- goal control -------------------------------------------------------

    fn onGoalEvent(ptr: *anyopaque, ev: goal_types.GoalEvent) void {
        const s = from(ptr);
        if (s.phase == .closing) return;
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const frame = switch (ev) {
            .updated => |u| blk: {
                var obj = json.emptyObject();
                json.put(a, &obj, "type", .{ .string = "system" }) catch return;
                json.put(a, &obj, "subtype", .{ .string = "goal_updated" }) catch return;
                json.put(a, &obj, "goal", goal_types.snapshotJson(a, u.goal) catch return) catch return;
                if (u.reason) |r| if (r.len > 0) json.put(a, &obj, "reason", .{ .string = r }) catch return;
                break :blk obj;
            },
            .cleared => |cl| blk: {
                var obj = json.emptyObject();
                json.put(a, &obj, "type", .{ .string = "system" }) catch return;
                json.put(a, &obj, "subtype", .{ .string = "goal_cleared" }) catch return;
                json.put(a, &obj, "goal_id", .{ .string = cl.goal_id }) catch return;
                if (cl.reason) |r| if (r.len > 0) json.put(a, &obj, "reason", .{ .string = r }) catch return;
                break :blk obj;
            },
        };
        s.session.emitter.emit(s.session.scope, .{ .system = frame });
    }

    fn continueGoalIfIdle(s: *ControlSession) void {
        if (s.phase == .closing or s.rt.root_cancel.requested()) {
            s.pending_goal_kickoff = false;
            return;
        }
        const g = s.session.o.goal orelse return;
        if (!g.isGoalActive()) {
            s.pending_goal_kickoff = false;
            return;
        }
        if (s.running and !s.session.turn_finishing) return;
        s.pending_goal_kickoff = true;
    }

    fn runGoalKickoff(s: *ControlSession) error{OutOfMemory}!void {
        const g = s.session.o.goal orelse return;
        g.refresh();
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const goal = (try g.getGoal(a)) orelse return;
        if (goal.status != .active) return;

        const kickoff = try goal_templates.renderGoalKickoffPrompt(a, goal, try time.iso(a, g.nowMs()));
        defer s.session.o.tasks.retry();
        try s.describeServers(s.arena.allocator());
        s.clearJoined();
        s.running = true;
        defer {
            s.running = false;
            s.session.scope.cancel.reset();
            s.session.message_uuid = null;
            s.session.replay_string = false;
        }
        s.session.failed = false;
        s.session.replay_string = false;
        s.session.message_uuid = null;
        try s.session.submitSynthetic(kickoff);
    }

    fn goalReply(s: *ControlSession, a: Allocator, id: []const u8, goal: ?goal_types.Goal) Allocator.Error!void {
        var out = json.emptyObject();
        try json.put(a, &out, "goal", if (goal) |val| try goal_types.snapshotJson(a, val) else .null);
        s.control.reply(id, out);
    }

    fn parseCustomContext(a: Allocator, v: ?json.Value) Allocator.Error!?json.Value {
        const val = v orelse return null;
        if (val != .object) return null;
        var out = json.emptyObject();
        for (val.object.keys(), val.object.values()) |k, entry| {
            if (k.len == 0 or entry != .string) return null;
            try json.put(a, &out, k, entry);
        }
        return out;
    }

    fn parseJsonSafeMaxTurns(a: Allocator, v: json.Value) Allocator.Error!union(enum) { ok: i64, err: []const u8 } {
        return switch (v) {
            .integer => |n| .{ .ok = n },
            .float => |f| blk: {
                const bound = @as(f64, @floatFromInt(goal_types.max_safe_integer));
                if (std.math.isFinite(f) and f == @trunc(f) and f >= -bound and f <= bound) {
                    break :blk .{ .ok = @intFromFloat(f) };
                }
                break :blk .{ .err = try std.fmt.allocPrint(a, "Goal maxTurns must be a positive safe integer or -1, received {d}.", .{f}) };
            },
            .number_string => |s| blk: {
                if (std.fmt.parseInt(i64, s, 10)) |n| break :blk .{ .ok = n } else |_| {}
                break :blk .{ .err = try std.fmt.allocPrint(a, "Goal maxTurns must be a positive safe integer or -1, received {s}.", .{s}) };
            },
            else => .{ .err = "max_turns must be a number or null" },
        };
    }

    fn handleSetGoal(s: *ControlSession, a: Allocator, id: []const u8, body: json.Value) Allocator.Error!void {
        const k = &s.control;
        const g = s.session.o.goal orelse return k.fail(id, "set_goal failed", null);

        var params: goal_manager.SetParams = .{};
        if (json.get(body, "objective")) |v| {
            if (v != .string) return k.fail(id, "invalid objective", null);
            params.objective = v.string;
        }
        if (json.get(body, "status")) |v| {
            if (v != .string) return k.fail(id, "invalid status", null);
            params.status = goal_types.GoalStatus.fromWire(v.string) orelse return k.fail(id, "invalid status", null);
        }
        if (json.get(body, "credits_budget")) |v| {
            switch (v) {
                .null => params.credits_budget = .clear,
                .integer => |n| params.credits_budget = .{ .set = @floatFromInt(n) },
                .float => |f| params.credits_budget = .{ .set = f },
                .number_string => |ns| {
                    const parsed = std.fmt.parseFloat(f64, ns) catch std.math.inf(f64);
                    params.credits_budget = .{ .set = parsed };
                },
                else => return k.fail(id, "invalid credits_budget", null),
            }
        }
        params.custom_context = try parseCustomContext(a, json.get(body, "custom_context"));

        switch (try g.setGoal(a, params)) {
            .ok => {},
            .err => |why| return k.fail(id, why, null),
        }
        const current = try g.getGoal(a);
        s.continueGoalIfIdle();
        try s.goalReply(a, id, current);
    }

    fn handleSetGoalMaxTurns(s: *ControlSession, a: Allocator, id: []const u8, body: json.Value) Allocator.Error!void {
        const k = &s.control;
        const g = s.session.o.goal orelse return k.fail(id, "set_goal_max_turns failed", null);

        const raw = json.get(body, "max_turns") orelse return k.fail(id, "max_turns must be a number or null", null);
        const max_turns: ?i64 = if (raw == .null) null else switch (try parseJsonSafeMaxTurns(a, raw)) {
            .ok => |n| n,
            .err => |why| return k.fail(id, why, null),
        };
        switch (try g.setGoalMaxTurns(a, max_turns)) {
            .ok => |n| k.reply(id, try json.object(a, .{ .goal_max_turns = n })),
            .err => |why| k.fail(id, why, null),
        }
    }

    fn handleGetGoal(s: *ControlSession, a: Allocator, id: []const u8) Allocator.Error!void {
        const g = s.session.o.goal orelse return s.control.fail(id, "get_goal failed", null);
        g.refresh();
        try s.goalReply(a, id, try g.getGoal(a));
    }

    fn handleResumeGoal(s: *ControlSession, a: Allocator, id: []const u8) Allocator.Error!void {
        const g = s.session.o.goal orelse return s.control.fail(id, "resume_goal failed", null);
        _ = g.activateAfterResume(true);
        const current = try g.getGoal(a);
        s.continueGoalIfIdle();
        try s.goalReply(a, id, current);
    }

    fn handleClearGoal(s: *ControlSession, a: Allocator, id: []const u8) Allocator.Error!void {
        const g = s.session.o.goal orelse return s.control.fail(id, "clear_goal failed", null);
        const cleared = g.clearGoal("user");
        s.pending_goal_kickoff = false;
        s.control.reply(id, try json.object(a, .{ .cleared = cleared }));
    }

    fn replySetModel(s: *ControlSession, a: Allocator, id: []const u8) Allocator.Error!void {
        if (s.o.headless_stream) {
            s.control.reply(id, try json.object(a, .{ .model = s.session.o.model_display }));
        } else {
            s.control.reply(id, null);
        }
    }

    fn applyModelRef(s: *ControlSession, ref: providers.Ref) void {
        s.session.scope.model_key = ref.model.key;
        s.session.o.model_display = ref.model.display_name;
        s.session.o.model_wire = ref.model.id;
        s.updateBudget() catch {}; // the list of skills is only longer or shorter then
        if (s.session.noted) s.session.recordRuntimeConfig() catch {};
    }

    /// Handles `set_model` with QC's `PreModelSwitch` (veto on deny/ask/stop) and
    /// `PostModelSwitch` (notification + context injection) hook lifecycle.
    fn handleSetModel(s: *ControlSession, a: Allocator, id: []const u8, body: json.Value) Allocator.Error!void {
        const key = util.trimSpace(json.str(body, "model"));
        if (key.len == 0) {
            if (s.o.headless_stream) return s.replySetModel(a, id);
            return s.control.fail(id, "missing model", null);
        }
        const ref = s.o.catalog.find(key) orelse return s.control.fail(id, try std.fmt.allocPrint(a, "Unknown model: {s}", .{key}), null);
        // Supersede any in-flight PreModelSwitch even when selecting the current model.
        s.model_switch_gen += 1;
        // Same-model requests do not fire Pre/PostModelSwitch hooks (matching QC modelSwitch.ts).
        if (std.mem.eql(u8, ref.model.key, s.session.scope.model_key)) {
            s.applyModelRef(ref);
            return s.replySetModel(a, id);
        }
        const has_pre = s.o.hooks.enabled and s.o.hooks.hasEvent(.PreModelSwitch);
        const has_post = s.o.hooks.enabled and s.o.hooks.hasEvent(.PostModelSwitch);
        if (!has_pre and !has_post) {
            s.applyModelRef(ref);
            return s.replySetModel(a, id);
        }

        const from_display = if (s.session.o.model_display.len > 0)
            s.session.o.model_display
        else if (s.o.catalog.find(s.session.scope.model_key)) |cur|
            cur.model.display_name
        else
            s.session.scope.model_key;
        const to_display = if (ref.model.display_name.len > 0) ref.model.display_name else ref.model.key;

        const Switch = struct {
            s: *ControlSession,
            arena: std.heap.ArenaAllocator,
            id: []const u8,
            ref: providers.Ref,
            from_model: []const u8,
            to_model: []const u8,
            gen: u64,
            has_post: bool,

            fn destroy(sw: *@This()) void {
                const gpa = sw.s.rt.gpa;
                sw.arena.deinit();
                gpa.destroy(sw);
            }

            fn finishOk(sw: *@This()) void {
                if (sw.s.phase != .closing) {
                    var scratch: std.heap.ArenaAllocator = .init(sw.s.rt.gpa);
                    defer scratch.deinit();
                    sw.s.replySetModel(scratch.allocator(), sw.id) catch sw.s.control.fail(sw.id, "Out of memory", null);
                }
                sw.destroy();
            }

            fn firePost(sw: *@This()) void {
                if (!sw.has_post) return sw.finishOk();
                const payload = json.object(sw.arena.allocator(), .{
                    .from_model = sw.from_model,
                    .to_model = sw.to_model,
                }) catch return sw.finishOk();
                const h = sw.s.o.hooks.hooks();
                h.fire(h.ptr, sw.s.session.scope, .PostModelSwitch, payload, .{ .ctx = sw, .func = afterPost });
            }

            fn afterPre(ctx: ?*anyopaque, _: *c.Runtime, o: *const c.HookOutcome) void {
                const sw: *@This() = @ptrCast(@alignCast(ctx.?));
                if (sw.s.phase == .closing or sw.s.model_switch_gen != sw.gen) {
                    if (sw.s.phase != .closing) sw.s.control.fail(sw.id, "Session target changed; model update cancelled.", null);
                    return sw.destroy();
                }
                if (o.stop or o.decision == .deny or o.decision == .ask) {
                    const reason = if (o.display_reason.len > 0)
                        o.display_reason
                    else if (o.stop_reason.len > 0)
                        o.stop_reason
                    else if (o.reason.len > 0)
                        o.reason
                    else
                        "Model switch blocked by PreModelSwitch hook.";
                    sw.s.control.fail(sw.id, reason, "MODEL_SWITCH_BLOCKED_BY_HOOK");
                    return sw.destroy();
                }
                sw.s.applyModelRef(sw.ref);
                sw.firePost();
            }

            fn afterPost(ctx: ?*anyopaque, _: *c.Runtime, _: *const c.HookOutcome) void {
                const sw: *@This() = @ptrCast(@alignCast(ctx.?));
                sw.finishOk();
            }
        };

        const sw = try s.rt.gpa.create(Switch);
        errdefer s.rt.gpa.destroy(sw);
        sw.* = .{
            .s = s,
            .arena = .init(s.rt.gpa),
            .id = "",
            .ref = ref,
            .from_model = "",
            .to_model = "",
            .gen = s.model_switch_gen,
            .has_post = has_post,
        };
        errdefer sw.arena.deinit();
        const sa = sw.arena.allocator();
        sw.id = try sa.dupe(u8, id);
        sw.from_model = try sa.dupe(u8, from_display);
        sw.to_model = try sa.dupe(u8, to_display);

        if (has_pre) {
            const payload = try json.object(sa, .{
                .from_model = sw.from_model,
                .to_model = sw.to_model,
            });
            const h = s.o.hooks.hooks();
            h.fire(h.ptr, s.session.scope, .PreModelSwitch, payload, .{ .ctx = sw, .func = Switch.afterPre });
        } else {
            s.applyModelRef(ref);
            sw.firePost();
        }
    }

    /// The running request keeps its model; the next one uses the new one.
    fn setModel(s: *ControlSession, key: []const u8) bool {
        const ref = s.o.catalog.find(key) orelse return false;
        s.applyModelRef(ref);
        return true;
    }

    /// The list of skills gets its share of what the new model can hold.
    fn updateBudget(s: *ControlSession) Allocator.Error!void {
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const budget = &s.session.o.skill_budget;
        const p = s.o.custom orelse return;
        budget.context_tokens = try p.selector.window(arena.allocator(), s.session.scope.model_key) orelse listing.unknown_context;
        budget.columns_per_token = try listing.columnsPerToken(arena.allocator(), s.session.o.model_wire);
    }

    /// Returns what is wrong with the mode, or null.
    fn setMode(s: *ControlSession, a: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
        const mode = for (std.enums.values(c.PermissionMode)) |m| {
            if (std.mem.eql(u8, m.wireName(), raw)) break m;
        } else return try std.fmt.allocPrint(a, "unknown permission_mode: {s}", .{raw});
        s.session.o.engine.setMode(mode) catch |e| return switch (e) {
            error.UnsupportedMode => try std.fmt.allocPrint(a, "Permission mode \"{s}\" is not supported by zoder", .{raw}),
            error.Disabled => Engine.disabled_text,
            error.PlanDisabled => Engine.plan_disabled_text,
            error.PlanBlocked => Engine.plan_blocked_text,
        };
        s.executor.reconsider();
        return null;
    }

    fn setServers(s: *ControlSession, a: Allocator, id: []const u8, body: json.Value) Allocator.Error!void {
        const servers = json.get(body, "servers") orelse .null;
        if (servers != .object) return s.control.fail(id, "`servers` must be an object keyed by server name", null);
        var list: std.ArrayList(mcp_config.Server) = .empty;
        var problems: std.ArrayList([2][]const u8) = .empty;
        var warnings: std.ArrayList([]const u8) = .empty;
        for (servers.object.keys(), servers.object.values()) |name, config| {
            if (config != .object) {
                try problems.append(a, .{ name, "Config must be an object" });
                continue;
            }
            // Those inside the host are fixed by `initialize`.
            if (std.mem.eql(u8, json.str(config, "type"), "sdk")) continue;
            switch (try mcp_config.parse(a, name, config, s.rt.env, .dynamic, "the SDK host", &warnings)) {
                .ok => |x| try list.append(a, x),
                .bad => |why| try problems.append(a, .{ name, why }),
            }
        }
        for (warnings.items) |w| s.session.say("Warning: {s}", .{w});
        const Reply = struct {
            s: *ControlSession,
            id: []const u8,

            fn done(ctx: *anyopaque, rt: *c.Runtime, r: *const McpManager.SetServers) void {
                const x: *@This() = @ptrCast(@alignCast(ctx));
                defer {
                    rt.gpa.free(x.id);
                    rt.gpa.destroy(x);
                }
                var arena: std.heap.ArenaAllocator = .init(rt.gpa);
                defer arena.deinit();
                x.send(arena.allocator(), r) catch x.s.control.fail(x.id, "Out of memory", null);
            }
            fn send(x: *@This(), al: Allocator, r: *const McpManager.SetServers) Allocator.Error!void {
                var errors = json.emptyObject();
                for (r.errors) |e| try json.put(al, &errors, e[0], .{ .string = e[1] });
                x.s.control.reply(x.id, try json.object(al, .{ .added = r.added, .removed = r.removed, .errors = errors }));
            }
        };
        const x = try s.rt.gpa.create(Reply);
        errdefer s.rt.gpa.destroy(x);
        x.* = .{ .s = s, .id = try s.rt.gpa.dupe(u8, id) };
        errdefer s.rt.gpa.free(x.id);
        try s.session.o.mcp.setDynamic(list.items, problems.items, .{ .ctx = x, .func = Reply.done });
    }

    fn listModels(ptr: *anyopaque, a: Allocator) Allocator.Error!json.Value {
        return from(ptr).models(a);
    }

    /// Never contains keys, headers or addresses.
    fn models(s: *ControlSession, a: Allocator) Allocator.Error!json.Value {
        var out = json.emptyArray(a);
        for (s.o.catalog.providers) |p| for (p.models) |m| try json.push(&out, try json.object(a, .{
            .value = m.key,
            .displayName = m.display_name,
            .description = "",
            .isEnabled = true,
            .isDefault = std.mem.eql(u8, m.key, s.session.scope.model_key),
            .source = "custom",
            .maxInputTokens = m.context_window,
        }));
        return out;
    }

    // ---- MCP servers in the host ----------------------------------------------

    /// Adds the servers of an `initialize` request and connects all servers of
    /// the session. One that fails is only reported.
    fn connectServers(s: *ControlSession, body: json.Value) error{OutOfMemory}!void {
        const overrides = json.get(body, "sdkMcpToolOverrides") orelse .null;
        for (json.arr(body, "sdkMcpServers")) |v| {
            const name = json.asStr(v) orelse continue;
            _ = try s.session.o.mcp.addSdk(name, json.get(overrides, name) orelse .null);
        }
        try s.session.connect();
    }

    fn wireStatus(x: McpClient.Status) []const u8 {
        return switch (x) {
            .connected => "connected",
            .pending, .connecting => "pending",
            .auth_required => "needs-auth",
            .disabled => "disabled",
            .disconnected, .blocked => "failed",
        };
    }

    const undeclared_text = "The SDK host did not offer this server";

    fn serverStatus(s: *ControlSession, a: Allocator) Allocator.Error!json.Value {
        var out = json.emptyArray(a);
        for (try s.session.o.mcp.statuses(a)) |x| {
            var list = json.emptyArray(a);
            if (x.status == .connected) for (x.tools) |*t| try json.push(&list, try json.object(a, .{ .name = t.qualified, .description = t.description, .annotations = try McpClient.statusAnnotations(a, t) }));
            // No addresses, arguments, variables or headers: they can hold keys.
            try json.push(&out, try json.object(a, .{
                .name = x.name,
                .status = wireStatus(x.status),
                .config = .{ .type = x.kind, .name = x.name, .command = @as(?[]const u8, if (x.command.len > 0) x.command else null) },
                .scope = @as(?[]const u8, if (std.mem.eql(u8, x.kind, "sdk")) null else x.scope),
                .tools = list,
                .@"error" = @as(?[]const u8, if (x.problem.len > 0) x.problem else null),
            }));
        }
        for (s.o.declared_servers) |name| if (s.session.o.mcp.find(name) == null) try json.push(&out, try json.object(a, .{
            .name = name,
            .status = "failed",
            .config = .{ .type = "sdk", .name = name },
            .tools = json.emptyArray(a),
            .@"error" = undeclared_text,
        }));
        if (s.o.fake_manager) if (s.o.manager) |m| for (try m.vtable.statuses(m.ptr, a)) |x| try json.push(&out, try json.object(a, .{
            .name = x.name,
            .status = wireStatus(x.status),
            .config = .{ .type = x.kind, .name = x.name },
            .tools = json.emptyArray(a),
            .@"error" = @as(?[]const u8, if (x.problem.len > 0) x.problem else null),
        }));
        return out;
    }

    /// For `init` frames.
    fn describeServers(s: *ControlSession, a: Allocator) Allocator.Error!void {
        var out: std.ArrayList(c.InitInfo.McpServer) = .empty;
        for (try s.session.o.mcp.statuses(a)) |x| {
            const st = if (s.o.headless_stream) switch (x.status) {
                .auth_required => "needs-auth",
                .disabled, .blocked => "disconnected",
                else => |t| @tagName(t),
            } else wireStatus(x.status);
            try out.append(a, .{ .name = x.name, .status = st });
        }
        for (s.o.declared_servers) |name| if (s.session.o.mcp.find(name) == null) try out.append(a, .{ .name = name, .status = "failed" });
        s.session.o.mcp_servers = out.items;
    }

    // ---- hooks --------------------------------------------------------------

    fn modelName(ptr: *const anyopaque) []const u8 {
        const s: *const ControlSession = @ptrCast(@alignCast(ptr));
        return s.session.o.model_display;
    }

    fn callHook(ptr: *anyopaque, r: HookEngine.Request, cont: HookEngine.ReplyCont) bool {
        const s = from(ptr);
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const relay = s.rt.gpa.create(HookRelay) catch return false;
        relay.* = .{ .cont = cont };
        s.sendHook(arena.allocator(), r, relay) catch |e| {
            s.rt.gpa.destroy(relay);
            if (e == error.TooLarge) s.session.say("Warning: the input of a hook is too large to send to the SDK host; the hook was skipped.", .{});
            return false;
        };
        return true;
    }

    fn sendHook(s: *ControlSession, a: Allocator, r: HookEngine.Request, relay: *HookRelay) Pending.SendError!void {
        const opts: Pending.Options = .{ .kind = .hook_callback, .timeout_ms = r.timeout_ms, .owner = r.scope };
        const cont: Pending.ReplyCont = .{ .ctx = relay, .func = HookRelay.onReply };
        var body = try json.object(a, .{ .subtype = "hook_callback", .callback_id = r.id, .input = r.input, .tool_use_id = r.tool_use_id });
        if (s.control.pending.send(body, opts, cont)) |_| return else |e| if (e != error.TooLarge) return e;
        // The result of the tool is what makes it large.
        const response = json.get(r.input, "tool_response") orelse return error.TooLarge;
        const text = try json.stringifyOpts(a, response, .{ .sort_keys = false });
        var short = try json.shallowCopy(a, r.input);
        try json.put(a, &short, "tool_response", try json.object(a, .{
            .truncated = true,
            .original_bytes = text.len,
            .preview = util.cutUtf8(text, hook_preview_bytes),
        }));
        body = try json.object(a, .{ .subtype = "hook_callback", .callback_id = r.id, .input = short, .tool_use_id = r.tool_use_id });
        _ = try s.control.pending.send(body, opts, cont);
    }

    /// Turns the reply to a control request into the reply of a hook.
    const HookRelay = struct {
        cont: HookEngine.ReplyCont,

        fn onReply(ctx: *anyopaque, rt: *c.Runtime, o: Pending.Outcome) void {
            const relay: *HookRelay = @ptrCast(@alignCast(ctx));
            const cont = relay.cont;
            rt.gpa.destroy(relay);
            cont.func(cont.ctx, rt, switch (o) {
                .success => |v| .{ .output = v },
                .failure, .cancelled => .failed,
            });
        }
    };

    // ---- initialize ---------------------------------------------------------

    /// What can follow a slash. `skills`: those that the model may use too.
    fn commandList(s: *ControlSession, a: Allocator, skills: bool) Allocator.Error!json.Value {
        const catalog = s.session.o.skills;
        var out = json.emptyArray(a);
        if (!skills) {
            try json.push(&out, try json.object(a, .{ .name = "compact", .description = "Summarizes the conversation to free up context", .argumentHint = "[instructions]" }));
            try json.push(&out, try json.object(a, .{ .name = "goal", .description = "Set or manage a persistent goal for the current session", .argumentHint = "<objective> [--turns <number>] | status | clear | pause | resume" }));
        }
        for (try catalog.commands(a)) |x| {
            if (skills and !catalog.allowed(x.name)) continue;
            try json.push(&out, try json.object(a, .{ .name = x.name, .description = x.description, .argumentHint = x.argument_hint }));
        }
        if (!skills) {
            for (try s.session.o.mcp.sessionPrompts(a)) |p| {
                const desc = if (p.description.len > 0) p.description else try std.fmt.allocPrint(a, "Invoke prompt {s}", .{p.short});
                try json.push(&out, try json.object(a, .{ .name = p.name, .description = desc, .argumentHint = "" }));
            }
        }
        return out;
    }

    fn initialize(s: *ControlSession, r: *Request) error{OutOfMemory}!void {
        const a = s.arena.allocator();
        if (try s.setUp(a, r.body)) |problem| {
            s.control.fail(r.id, problem, null);
            s.session.reject(problem, null);
            s.session.fatal = exit_code.failure;
            return s.stop();
        }
        if (s.phase == .closing) return s.control.fail(r.id, closing_text, null);
        s.session.announce();
        s.control.reply(r.id, try json.object(a, .{
            .commands = try s.commandList(a, false),
            .agents = try s.agentList(a),
            .agents_failed = try s.failedAgents(a),
            .skills = try s.commandList(a, true),
            .output_style = s.o.output_style,
            .available_output_styles = s.o.available_output_styles,
            .models = try s.models(a),
            .account = json.emptyObject(),
            .capabilities = @as([]const []const u8, &capabilities),
            .permissionMode = s.session.o.engine.effectiveMode(s.session.scope).wireName(),
            .pid = std.c.getpid(),
        }));
        try s.session.begin(); // the first Turn waits for the hooks
        if (s.phase == .initializing) s.phase = .ready;
        if (s.oauth) |*x| {
            x.ready = s.phase == .ready;
            x.advance();
        }
    }

    /// Applies the request, or returns what is wrong with it. Checks
    /// everything before it changes anything.
    fn setUp(s: *ControlSession, a: Allocator, body: json.Value) error{OutOfMemory}!?[]const u8 {
        if (try problemWith(a, body)) |text| return text;
        if (json.get(body, "goalMaxTurns")) |v| if (s.session.o.goal) |g| {
            const mt = switch (try parseJsonSafeMaxTurns(a, v)) {
                .ok => |n| n,
                .err => |why| return why,
            };
            switch (try g.setGoalMaxTurns(a, mt)) {
                .ok => {},
                .err => |why| return why,
            }
        };
        const model = json.str(body, "model");
        if (model.len > 0 and !s.setModel(model)) return try std.fmt.allocPrint(a, "Unknown model: {s}", .{model});
        const mode = json.str(body, "permissionMode");
        if (mode.len > 0) if (try s.setMode(a, mode)) |text| return text;
        const shown = &s.session.o.args;
        s.session.showAgents(
            json.boolOr(body, "includePartialMessages", shown.include_partial_messages),
            json.boolOr(body, "forwardSubagentText", shown.forward_subagent_text),
        );
        if (json.get(body, "systemPrompt")) |v| if (v == .string) {
            s.o.prompt.override = v.string;
        };
        if (json.get(body, "appendSystemPrompt")) |v| if (v == .string) {
            s.o.prompt.append = v.string;
        };
        // The request is freed after this call.
        const own = try json.object(a, .{ .o = s.o.prompt.override, .a = s.o.prompt.append });
        const kept = try json.clone(a, own);
        s.o.prompt.override = if (json.get(kept, "o")) |v| v.string else null;
        s.o.prompt.append = if (json.get(kept, "a")) |v| v.string else null;
        if (json.boolean(body, "modelPolicyProvider")) if (s.o.custom) |p| {
            s.policy = .{ .control = &s.control, .selector = &p.selector, .scope = s.session.scope, .models = .{ .ptr = s, .list = listModels } };
            p.policy = s.policy.?.modelPolicy();
        };
        if (json.get(body, "skills")) |v| if (v == .array) {
            const list = try a.alloc([]const u8, v.array.items.len);
            for (list, v.array.items) |*x, y| x.* = y.string; // checked above
            try s.session.o.skills.setAllowlist(list);
        };
        s.o.prompt.skills = (try s.session.o.skills.modelVisible(a, true)).len > 0;
        if (json.get(body, "hooks")) |v| try s.o.hooks.registerCallbacks(v);
        try s.connectServers(body);
        try s.describeServers(a);
        // Behind the servers, whose tools an agent can leave out.
        if (json.get(body, "agents")) |v| if (v == .object) try s.registerAgents(a, v);
        if (try s.becomeAgent(a)) |problem| return problem;
        s.o.prompt.tools = s.session.scope.tools;
        s.o.prompt.explore = if (s.session.o.agents.registry.get("Explore")) |d|
            (try agent_registry.refusal(a, d, s.session.scope.tools, try s.session.o.engine.deniedAgents(a))) == null
        else
            false;
        s.session.setSystem(try prompt.system(a, s.o.prompt));
        return null;
    }

    fn registerAgents(s: *ControlSession, a: Allocator, v: json.Value) Allocator.Error!void {
        const registry = s.session.o.agents.registry;
        const got = try registry.addSdk(a, v);
        s.agents_failed = got.failed;
        for (got.failed) |f| s.session.say("[agents] {s}: {s}", .{ f.name orelse f.location, f.message });
    }

    /// `--agent` can name a type that only the host defines. Once it is applied
    /// nothing changes any more.
    fn becomeAgent(s: *ControlSession, a: Allocator) Allocator.Error!?[]const u8 {
        const name = s.o.agent orelse return null;
        if (s.session.o.main_agent != null) return null;
        const agents = s.session.o.agents;
        const d = agents.registry.get(name) orelse return null;
        // Without providers there is only the model of the test.
        if (s.o.custom != null) if (d.model) |wanted| switch (try agent_model.resolve(a, s.o.catalog, wanted)) {
            .found => |m| _ = s.setModel(m.key),
            .ambiguous => |why| return why,
            .missing => return try agent_model.notApplied(a, wanted, name),
        };
        try s.session.becomeAgent(d);
        s.o.prompt.agent = agents.registry.texts.prompt(d, s.session.scope.tools, s.session.o.registry);
        return null;
    }

    fn agentList(s: *ControlSession, a: Allocator) Allocator.Error!json.Value {
        var out = json.emptyArray(a);
        for (s.session.o.agents.registry.active.values()) |d| try json.push(&out, try json.object(a, .{ .name = d.name, .description = d.description, .model = d.model }));
        return out;
    }

    /// null when all of them can be used.
    fn failedAgents(s: *ControlSession, a: Allocator) Allocator.Error!?json.Value {
        if (s.agents_failed.len == 0) return null;
        var out = json.emptyArray(a);
        for (s.agents_failed) |f| try json.push(&out, try json.object(a, .{ .name = f.name, .@"error" = f.message }));
        return out;
    }

    fn problemWith(a: Allocator, body: json.Value) Allocator.Error!?[]const u8 {
        if (json.get(body, "goalMaxTurns")) |v| {
            if (v != .integer and v != .float and v != .number_string) return "goalMaxTurns must be a number";
            const mt = switch (try parseJsonSafeMaxTurns(a, v)) {
                .ok => |n| n,
                .err => |why| return why,
            };
            if (try goal_types.validateMaxTurns(a, mt)) |why| return why;
        }
        if (json.get(body, "skills")) |v| if (v != .null) {
            if (v != .array) return "invalid skills allowlist";
            for (v.array.items) |x| if (x != .string) return "invalid skills allowlist";
        };
        if (json.boolean(body, "enableFileCheckpointing")) return "File checkpointing is not supported by zoder";
        for ([_][]const u8{ "memory", "evolution", "hostActions", "resolveSessionArtifacts", "asyncUserInteraction", "modelRequestPatches" }) |name| {
            if (json.get(body, name)) |v| if (filled(v)) return try std.fmt.allocPrint(a, "Unsupported initialize option: {s}", .{name});
        }
        return null;
    }

    fn filled(v: json.Value) bool {
        return switch (v) {
            .null => false,
            .bool => |b| b,
            .array => |x| x.items.len > 0,
            .object => |x| x.count() > 0,
            .string => |x| x.len > 0,
            else => true,
        };
    }
};
