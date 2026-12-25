//! Durable workflow execution journal for prefix-replay resume.
//!
//! Follows qodercli's `workflows/workflow-journal.ts`. Keys use the exact same
//! `v2:<sha256>` chain over `(previousKey, prompt, stableOptions)` so runs
//! created by zoder or qodercli can be resumed by either program. Each record
//! is written and synced immediately, and torn trailing lines from a kill are
//! skipped safely on load (and separated with a newline before appending).

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const types = @import("types.zig");
const storage = @import("storage.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const initial_key = "v2:";

pub fn computeWorkflowJournalKey(a: Allocator, previous_key: []const u8, input: types.JournalKeyInput) Allocator.Error![]const u8 {
    var opts = json.emptyObject();
    if (input.agent_type) |v| try json.put(a, &opts, "agentType", .{ .string = v });
    if (input.bash_command_clamp.len > 0) {
        var arr = json.emptyArray(a);
        for (input.bash_command_clamp) |s| try json.push(&arr, .{ .string = s });
        try json.put(a, &opts, "bashCommandClamp", arr);
    }
    if (input.disallowed_tools.len > 0) {
        var arr = json.emptyArray(a);
        for (input.disallowed_tools) |s| try json.push(&arr, .{ .string = s });
        try json.put(a, &opts, "disallowedTools", arr);
    }
    if (input.effort) |e| try json.put(a, &opts, "effort", .{ .string = e.wireName() });
    if (input.isolation) |iso| try json.put(a, &opts, "isolation", .{ .string = iso.wireName() });
    if (input.model) |m| try json.put(a, &opts, "model", .{ .string = m });
    if (input.schema) |s| try json.put(a, &opts, "schema", s);

    // `json.stringify` sorts all object keys recursively and omits whitespace,
    // matching QC's `json-stable-stringify`.
    const stable_options = try json.stringify(a, opts);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(previous_key);
    hasher.update("\x00");
    hasher.update(input.prompt);
    hasher.update("\x00");
    hasher.update(stable_options);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(a, "v2:{s}", .{&hex});
}

pub const FileJournal = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    io: Io,
    read_path: []const u8,
    append_path: []const u8,
    results: std.StringHashMapUnmanaged(types.AgentResult) = .empty,
    previous_key: []const u8 = initial_key,
    prefix_missed: bool = false,
    checked_trailing_nl: bool = false,

    pub fn load(gpa: Allocator, io: Io, read_path: []const u8, append_path: []const u8) !*FileJournal {
        const j = try gpa.create(FileJournal);
        errdefer gpa.destroy(j);
        j.* = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .io = io,
            .read_path = undefined,
            .append_path = undefined,
        };
        errdefer j.deinit();
        const a = j.arena.allocator();
        j.read_path = try a.dupe(u8, read_path);
        j.append_path = try a.dupe(u8, append_path);
        try j.loadExisting();
        return j;
    }

    pub fn deinit(self: *FileJournal) void {
        self.results.deinit(self.gpa);
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    pub fn asJournal(self: *FileJournal) types.Journal {
        return .{
            .ctx = self,
            .next_cached_result = nextCachedResultCb,
            .append_started = appendStartedCb,
            .append_result = appendResultCb,
            .append_event = appendEventCb,
        };
    }

    fn loadExisting(self: *FileJournal) !void {
        const a = self.arena.allocator();
        const raw = Io.Dir.cwd().readFileAlloc(self.io, self.read_path, a, .limited(64 << 20)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            // Tolerate a torn or corrupt JSONL line (e.g. after SIGKILL).
            const parsed = json.parseOrNull(a, line) orelse continue;
            if (parsed != .object) continue;
            if (!std.mem.eql(u8, json.str(parsed, "type"), "result")) continue;
            const key = json.str(parsed, "key");
            if (key.len == 0) continue;
            const res_val = json.get(parsed, "result") orelse continue;
            if (res_val != .object) continue;
            const res = parseAgentResult(res_val);
            try self.results.put(self.gpa, key, res);
        }
    }

    pub fn nextCachedResult(self: *FileJournal, call_arena: Allocator, input: types.JournalKeyInput) Allocator.Error!types.JournalCacheHit {
        const key = try computeWorkflowJournalKey(self.arena.allocator(), self.previous_key, input);
        self.previous_key = key;
        const ret_key = try call_arena.dupe(u8, key);
        if (self.prefix_missed) return .{ .key = ret_key };
        const cached = self.results.get(key) orelse {
            self.prefix_missed = true;
            return .{ .key = ret_key };
        };
        var hit = try cloneAgentResult(call_arena, cached);
        hit.cached = true;
        return .{ .key = ret_key, .result = hit };
    }

    pub fn appendStarted(self: *FileJournal, key: []const u8, agent_id: ?[]const u8) void {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var obj = json.emptyObject();
        json.put(a, &obj, "type", .{ .string = "started" }) catch return;
        json.put(a, &obj, "key", .{ .string = key }) catch return;
        if (agent_id) |id| json.put(a, &obj, "agentId", .{ .string = id }) catch return;
        json.put(a, &obj, "timestamp", .{ .integer = nowWallMs(self.io) }) catch return;
        self.appendJsonLine(a, obj);
    }

    pub fn appendEvent(self: *FileJournal, key: []const u8, event: types.JournalEvent, agent_id: ?[]const u8) void {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var ev = json.emptyObject();
        json.put(a, &ev, "kind", .{ .string = @tagName(event.kind) }) catch return;
        if (event.attempt) |att| json.put(a, &ev, "attempt", .{ .integer = @intCast(att) }) catch return;
        if (event.max_attempts) |ma| json.put(a, &ev, "maxAttempts", .{ .integer = @intCast(ma) }) catch return;
        if (event.reason) |r| json.put(a, &ev, "reason", .{ .string = eventReasonWire(r) }) catch return;
        if (event.error_message) |em| json.put(a, &ev, "error", .{ .string = em }) catch return;

        var obj = json.emptyObject();
        json.put(a, &obj, "type", .{ .string = "event" }) catch return;
        json.put(a, &obj, "key", .{ .string = key }) catch return;
        if (agent_id) |id| json.put(a, &obj, "agentId", .{ .string = id }) catch return;
        json.put(a, &obj, "event", ev) catch return;
        json.put(a, &obj, "timestamp", .{ .integer = nowWallMs(self.io) }) catch return;
        self.appendJsonLine(a, obj);
    }

    pub fn appendResult(self: *FileJournal, key: []const u8, result: types.AgentResult, agent_id: ?[]const u8) void {
        var live = cloneAgentResult(self.arena.allocator(), result) catch return;
        live.cached = false;
        const owned_key = self.arena.allocator().dupe(u8, key) catch return;
        self.results.put(self.gpa, owned_key, live) catch {};

        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const res_val = agentResultToJson(a, live) catch return;

        var obj = json.emptyObject();
        json.put(a, &obj, "type", .{ .string = "result" }) catch return;
        json.put(a, &obj, "key", .{ .string = key }) catch return;
        if (agent_id) |id| json.put(a, &obj, "agentId", .{ .string = id }) catch return;
        json.put(a, &obj, "result", res_val) catch return;
        json.put(a, &obj, "timestamp", .{ .integer = nowWallMs(self.io) }) catch return;
        self.appendJsonLine(a, obj);
    }

    fn appendJsonLine(self: *FileJournal, a: Allocator, obj: json.Value) void {
        if (std.fs.path.dirname(self.append_path)) |parent| {
            storage.ensureDir(a, self.io, parent) catch return;
        }
        const serialized = json.stringifyOpts(a, obj, .{ .sort_keys = false }) catch return;

        // If an earlier run was SIGKILLed mid-line, make sure our new record
        // starts on its own line rather than being glued onto the torn tail.
        var needs_leading_nl = false;
        if (!self.checked_trailing_nl) {
            self.checked_trailing_nl = true;
            if (Io.Dir.cwd().openFile(self.io, self.append_path, .{ .mode = .read_only })) |rf| {
                defer rf.close(self.io);
                if (rf.length(self.io)) |len| {
                    if (len > 0) {
                        var last: [1]u8 = undefined;
                        if (rf.readPositionalAll(self.io, &last, len - 1)) |n| {
                            if (n == 1 and last[0] != '\n') needs_leading_nl = true;
                        } else |_| {}
                    }
                } else |_| {}
            } else |_| {}
        }

        const line = if (needs_leading_nl)
            std.fmt.allocPrint(a, "\n{s}\n", .{serialized}) catch return
        else
            std.fmt.allocPrint(a, "{s}\n", .{serialized}) catch return;

        const path_z = a.allocSentinel(u8, self.append_path.len, 0) catch return;
        @memcpy(path_z, self.append_path);
        const fd = std.posix.openatZ(std.posix.AT.FDCWD, path_z, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .APPEND = true,
        }, 0o600) catch return;
        defer std.Io.Threaded.closeFd(fd);

        var written: usize = 0;
        while (written < line.len) {
            const rc = std.c.write(fd, line.ptr + written, line.len - written);
            if (rc <= 0) {
                if (std.c.errno(rc) == .INTR) continue;
                return;
            }
            written += @intCast(rc);
        }
        _ = std.c.fsync(fd);
    }

    fn nextCachedResultCb(ctx: ?*anyopaque, arena: Allocator, input: types.JournalKeyInput) Allocator.Error!types.JournalCacheHit {
        const self: *FileJournal = @ptrCast(@alignCast(ctx.?));
        return self.nextCachedResult(arena, input);
    }

    fn appendStartedCb(ctx: ?*anyopaque, key: []const u8, agent_id: ?[]const u8) void {
        const self: *FileJournal = @ptrCast(@alignCast(ctx.?));
        self.appendStarted(key, agent_id);
    }

    fn appendResultCb(ctx: ?*anyopaque, key: []const u8, result: types.AgentResult, agent_id: ?[]const u8) void {
        const self: *FileJournal = @ptrCast(@alignCast(ctx.?));
        self.appendResult(key, result, agent_id);
    }

    fn appendEventCb(ctx: ?*anyopaque, key: []const u8, event: types.JournalEvent, agent_id: ?[]const u8) void {
        const self: *FileJournal = @ptrCast(@alignCast(ctx.?));
        self.appendEvent(key, event, agent_id);
    }
};

fn nowWallMs(io: Io) i64 {
    return @divTrunc(util.nowNs(io), std.time.ns_per_ms);
}

fn eventReasonWire(r: types.JournalEventReason) []const u8 {
    return switch (r) {
        .stalled => "stalled",
        .user_retry => "user-retry",
        .user_skip => "user-skip",
        .@"error" => "error",
    };
}

fn parseAgentResult(v: json.Value) types.AgentResult {
    const state_str = json.str(v, "state");
    const state: types.AgentResultState = if (std.mem.eql(u8, state_str, "error"))
        .@"error"
    else if (std.mem.eql(u8, state_str, "backgrounded"))
        .backgrounded
    else
        .done;

    const api_err = json.str(v, "apiError");
    const agent_id = json.str(v, "agentId");
    const agent_type = json.str(v, "agentType");
    const output_path = json.str(v, "outputPath");
    const transcript_path = json.str(v, "transcriptPath");
    const err_msg = json.str(v, "error");

    return .{
        .content = json.str(v, "content"),
        .state = state,
        .api_error = if (api_err.len > 0) api_err else null,
        .agent_id = if (agent_id.len > 0) agent_id else null,
        .agent_type = if (agent_type.len > 0) agent_type else null,
        .output_path = if (output_path.len > 0) output_path else null,
        .transcript_path = if (transcript_path.len > 0) transcript_path else null,
        .structured = json.get(v, "structured"),
        .cached = json.boolean(v, "cached"),
        .attempts = optU32(v, "attempts"),
        .skipped = json.boolean(v, "skipped"),
        .error_message = if (err_msg.len > 0) err_msg else null,
        .tokens = optU64(v, "tokens"),
        .tool_calls = optU64(v, "toolCalls"),
    };
}

fn optU32(v: json.Value, key: []const u8) ?u32 {
    const val = json.get(v, key) orelse return null;
    if (val == .integer and val.integer >= 0) return std.math.cast(u32, val.integer);
    return null;
}

fn optU64(v: json.Value, key: []const u8) ?u64 {
    const val = json.get(v, key) orelse return null;
    if (val == .integer and val.integer >= 0) return @intCast(val.integer);
    return null;
}

fn agentResultToJson(a: Allocator, r: types.AgentResult) Allocator.Error!json.Value {
    var obj = json.emptyObject();
    try json.put(a, &obj, "content", .{ .string = r.content });
    try json.put(a, &obj, "state", .{ .string = @tagName(r.state) });
    if (r.api_error) |s| try json.put(a, &obj, "apiError", .{ .string = s });
    if (r.agent_id) |s| try json.put(a, &obj, "agentId", .{ .string = s });
    if (r.agent_type) |s| try json.put(a, &obj, "agentType", .{ .string = s });
    if (r.output_path) |s| try json.put(a, &obj, "outputPath", .{ .string = s });
    if (r.transcript_path) |s| try json.put(a, &obj, "transcriptPath", .{ .string = s });
    if (r.structured) |s| try json.put(a, &obj, "structured", s);
    try json.put(a, &obj, "cached", .{ .bool = r.cached });
    if (r.attempts) |n| try json.put(a, &obj, "attempts", .{ .integer = @intCast(n) });
    if (r.skipped) try json.put(a, &obj, "skipped", .{ .bool = true });
    if (r.error_message) |s| try json.put(a, &obj, "error", .{ .string = s });
    if (r.tokens) |n| try json.put(a, &obj, "tokens", .{ .integer = @intCast(n) });
    if (r.tool_calls) |n| try json.put(a, &obj, "toolCalls", .{ .integer = @intCast(n) });
    return obj;
}

fn cloneAgentResult(a: Allocator, r: types.AgentResult) Allocator.Error!types.AgentResult {
    return .{
        .content = try a.dupe(u8, r.content),
        .state = r.state,
        .api_error = if (r.api_error) |s| try a.dupe(u8, s) else null,
        .agent_id = if (r.agent_id) |s| try a.dupe(u8, s) else null,
        .agent_type = if (r.agent_type) |s| try a.dupe(u8, s) else null,
        .output_path = if (r.output_path) |s| try a.dupe(u8, s) else null,
        .transcript_path = if (r.transcript_path) |s| try a.dupe(u8, s) else null,
        .structured = if (r.structured) |s| try json.clone(a, s) else null,
        .cached = r.cached,
        .attempts = r.attempts,
        .skipped = r.skipped,
        .error_message = if (r.error_message) |s| try a.dupe(u8, s) else null,
        .tokens = r.tokens,
        .tool_calls = r.tool_calls,
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "workflow journal: key format matches QC sha256 chain and prefix replay" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    // Verify deterministic key matches `v2:sha256("v2:\0hello\0{}")`.
    const k1 = try computeWorkflowJournalKey(a, initial_key, .{ .prompt = "hello" });
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("v2:\x00hello\x00{}");
    var d: [32]u8 = undefined;
    h.final(&d);
    const want1 = try std.fmt.allocPrint(a, "v2:{s}", .{&std.fmt.bytesToHex(d, .lower)});
    try testing.expectEqualStrings(want1, k1);

    // Schema key order does not change the hash.
    const s1 = try json.parse(a, "{\"type\":\"object\",\"properties\":{\"b\":{\"type\":\"number\"},\"a\":{\"type\":\"string\"}}}");
    const s2 = try json.parse(a, "{\"properties\":{\"a\":{\"type\":\"string\"},\"b\":{\"type\":\"number\"}},\"type\":\"object\"}");
    const ks1 = try computeWorkflowJournalKey(a, initial_key, .{ .prompt = "p", .schema = s1, .effort = .low, .model = "m" });
    const ks2 = try computeWorkflowJournalKey(a, initial_key, .{ .prompt = "p", .schema = s2, .effort = .low, .model = "m" });
    try testing.expectEqualStrings(ks1, ks2);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const jpath = try std.fs.path.join(a, &.{ root, "journal.jsonl" });

    // Write two results, then append a torn trailing line (simulating SIGKILL).
    {
        const j = try FileJournal.load(testing.allocator, io, jpath, jpath);
        defer j.deinit();
        const h1 = try j.nextCachedResult(a, .{ .prompt = "step 1" });
        try testing.expect(h1.result == null);
        j.appendResult(h1.key, .{ .content = "out-1", .tokens = 10, .tool_calls = 1 }, "a1");
        const h2 = try j.nextCachedResult(a, .{ .prompt = "step 2" });
        j.appendResult(h2.key, .{ .content = "out-2", .tokens = 20, .tool_calls = 2 }, "a2");
    }
    // Append torn JSON line without trailing newline.
    {
        const existing = try Io.Dir.cwd().readFileAlloc(io, jpath, a, .limited(1 << 20));
        const torn = try std.mem.concat(a, u8, &.{ existing, "{\"type\":\"result\",\"key\":\"v2:dead" });
        try storage.atomicWriteFile(a, io, jpath, torn);
    }

    // Reload: step 1 hits cache, edited step 2 misses, step 3 misses even if unchanged later,
    // and appending a new record inserts a newline before it so it stays valid JSONL.
    {
        const j = try FileJournal.load(testing.allocator, io, jpath, jpath);
        defer j.deinit();
        const r1 = try j.nextCachedResult(a, .{ .prompt = "step 1" });
        try testing.expect(r1.result != null);
        try testing.expect(r1.result.?.cached);
        try testing.expectEqualStrings("out-1", r1.result.?.content);

        const r2 = try j.nextCachedResult(a, .{ .prompt = "step 2 edited" });
        try testing.expect(r2.result == null);
        j.appendResult(r2.key, .{ .content = "out-2-new" }, "a2b");
    }

    // Reload again: step 1 and edited step 2 both replay from cache!
    {
        const j = try FileJournal.load(testing.allocator, io, jpath, jpath);
        defer j.deinit();
        const r1 = try j.nextCachedResult(a, .{ .prompt = "step 1" });
        try testing.expectEqualStrings("out-1", r1.result.?.content);
        const r2 = try j.nextCachedResult(a, .{ .prompt = "step 2 edited" });
        try testing.expect(r2.result != null);
        try testing.expectEqualStrings("out-2-new", r2.result.?.content);
    }
}
