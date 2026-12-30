//! One main thread, worker jobs, and a completion queue.
//!
//! The main thread owns all mutable state and runs every continuation. Jobs
//! block on I/O elsewhere and hand their result back through the queue. The
//! main thread sleeps on a futex until something arrives or a timer is due, so
//! an idle process does not wake up at all. Queue nodes are allocated before a
//! job starts: reporting a result can never fail.

const Runtime = @This();

const std = @import("std");
const util = @import("../base/util.zig");
const Cancel = @import("Cancel.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

gpa: Allocator,
io: Io,
env: *const std.process.Environ.Map,
/// Parent of every scope's token.
root_cancel: Cancel = .{},
/// Runs once, on the main thread, after `root_cancel` was set. For waits that
/// no job watches, such as questions to the host.
on_cancel: ?Cont = null,
/// The loop has returned once since `root_cancel` was set.
cancel_noticed: bool = false,

mutex: Io.Mutex = .init,
head: ?*Node = null,
tail: ?*Node = null,
/// Spare nodes for `complete`, guarded by `mutex`.
spare: ?*Node = null,
spare_count: usize = 0,
/// Changes whenever the main thread has a reason to look around.
wake_seq: std.atomic.Value(u32) = .init(0),

jobs: Io.Group = .init,
/// Jobs whose continuation has not run yet. Main thread only.
inflight: usize = 0,
timers: std.ArrayList(Timer) = .empty,
next_timer: TimerId = 1,

const spare_target = 32;

pub const Result = struct {
    ok: bool = true,
    text: []const u8 = "",
    data: ?*anyopaque = null,
    /// Called by Runtime after the continuation returns.
    free: ?*const fn (*anyopaque, Allocator) void = null,
};

/// Runs on the main thread exactly once.
pub const Cont = struct {
    ctx: ?*anyopaque = null,
    func: ?*const fn (ctx: ?*anyopaque, rt: *Runtime, r: Result) void = null,
};

pub const TimerId = u64;
const Timer = struct { id: TimerId, due_ms: i64, cont: Cont };

/// A queue entry. Embed one in an object to post it without allocating; it
/// must stay alive and must not be posted again until its continuation runs.
pub const Node = struct {
    cont: Cont,
    result: Result = .{},
    next: ?*Node = null,
    /// Releases what the node belongs to, after the continuation returned.
    dispose: ?*const fn (*Node, *Runtime) void = null,
};

pub const Options = struct { env: *const std.process.Environ.Map };

pub fn init(gpa: Allocator, io: Io, opts: Options) error{OutOfMemory}!*Runtime {
    const rt = try gpa.create(Runtime);
    errdefer gpa.destroy(rt);
    rt.* = .{ .gpa = gpa, .io = io, .env = opts.env };
    errdefer rt.freeSpares();
    while (rt.spare_count < spare_target) try rt.addSpare();
    return rt;
}

/// Cancels everything, runs the remaining continuations, joins every job, then
/// frees. Timers that are not due are dropped.
pub fn deinit(rt: *Runtime) void {
    rt.root_cancel.set();
    while (rt.busy()) rt.pumpOnce();
    rt.jobs.await(rt.io) catch {};
    rt.timers.deinit(rt.gpa);
    rt.freeSpares();
    rt.gpa.destroy(rt);
}

/// The type of the second parameter of a job function.
fn Payload(comptime func: anytype) type {
    return @FieldType(std.meta.ArgsTuple(@TypeOf(func)), "1");
}

/// Runs `func(arena, payload)` off the main thread; `cont` receives its Result.
/// The arena lives until the continuation returns, so the result may point
/// into it. Pointers inside `payload` must stay valid until then as well.
pub fn spawn(rt: *Runtime, cont: Cont, comptime func: anytype, payload: Payload(func)) error{OutOfMemory}!void {
    const Job = struct {
        node: Node,
        rt: *Runtime,
        arena: std.heap.ArenaAllocator,
        payload: Payload(func),

        fn run(job: *@This()) void {
            job.node.result = func(job.arena.allocator(), job.payload);
            job.rt.post(&job.node);
        }

        fn dispose(node: *Node, r: *Runtime) void {
            const job: *@This() = @fieldParentPtr("node", node);
            job.arena.deinit();
            r.gpa.destroy(job);
            r.inflight -= 1;
        }
    };
    const job = try rt.gpa.create(Job);
    job.* = .{
        .node = .{ .cont = cont, .dispose = Job.dispose },
        .rt = rt,
        .arena = .init(rt.gpa),
        .payload = payload,
    };
    rt.inflight += 1;
    // Without a spare thread the job runs here; its result is still queued, so
    // callers see the same order.
    rt.jobs.concurrent(rt.io, Job.run, .{job}) catch Job.run(job);
}

/// Like `spawn`, for work that goes on until somebody ends it. It gets a thread
/// of its own; a pool could be full of such work.
pub fn spawnThread(rt: *Runtime, cont: Cont, comptime func: anytype, payload: Payload(func)) error{ OutOfMemory, NoThread }!void {
    const Job = struct {
        node: Node,
        rt: *Runtime,
        arena: std.heap.ArenaAllocator,
        payload: Payload(func),
        thread: std.Thread,

        fn run(job: *@This()) void {
            job.node.result = func(job.arena.allocator(), job.payload);
            job.rt.post(&job.node);
        }

        fn dispose(node: *Node, r: *Runtime) void {
            const job: *@This() = @fieldParentPtr("node", node);
            job.thread.join(); // it is only leaving `post`
            job.arena.deinit();
            r.gpa.destroy(job);
            r.inflight -= 1;
        }
    };
    const job = try rt.gpa.create(Job);
    errdefer rt.gpa.destroy(job);
    job.* = .{ .node = .{ .cont = cont, .dispose = Job.dispose }, .rt = rt, .arena = .init(rt.gpa), .payload = payload, .thread = undefined };
    rt.inflight += 1;
    errdefer rt.inflight -= 1;
    // The continuation runs on this thread, so not before `thread` is set.
    job.thread = std.Thread.spawn(.{}, Job.run, .{job}) catch return error.NoThread;
}

/// Queues `cont(r)`. Any thread; never fails. What `r` points to must stay
/// valid until the continuation ran.
pub fn complete(rt: *Runtime, cont: Cont, r: Result) void {
    const node = rt.takeSpare() orelse rt.gpa.create(Node) catch
        @panic("out of memory: no completion node left"); // dropping a result would hang its waiter
    node.* = .{ .cont = cont, .result = r, .dispose = recycle };
    rt.post(node);
}

/// Queues an embedded node. Any thread.
pub fn post(rt: *Runtime, node: *Node) void {
    rt.mutex.lockUncancelable(rt.io);
    node.next = null;
    if (rt.tail) |t| t.next = node else rt.head = node;
    rt.tail = node;
    rt.mutex.unlock(rt.io);
    rt.wake();
}

/// Makes the main thread run one more loop iteration. Async-signal-safe.
pub fn wake(rt: *Runtime) void {
    _ = rt.wake_seq.fetchAdd(1, .release);
    rt.io.futexWake(u32, &rt.wake_seq.raw, 1);
}

/// Runs `cont` on the main thread after `ms` milliseconds.
pub fn after(rt: *Runtime, ms: u64, cont: Cont) error{OutOfMemory}!TimerId {
    const id = rt.next_timer;
    try rt.timers.append(rt.gpa, .{ .id = id, .due_ms = util.monoMs(rt.io) +| std.math.lossyCast(i64, ms), .cont = cont });
    rt.next_timer += 1;
    return id;
}

/// The continuation will not run. Does nothing if it already did.
pub fn cancelTimer(rt: *Runtime, id: TimerId) void {
    for (rt.timers.items, 0..) |t, i| if (t.id == id) {
        _ = rt.timers.orderedRemove(i);
        return;
    };
}

/// Pumps until `done.*` is true. A continuation must set it.
pub fn pumpUntil(rt: *Runtime, done: *const bool) void {
    while (!done.*) rt.pumpOnce();
}

/// Runs whatever is ready; waits first when nothing is. May return without
/// having run a continuation.
pub fn pumpOnce(rt: *Runtime) void {
    const seq = rt.wake_seq.load(.acquire);
    if (rt.on_cancel) |cont| if (rt.root_cancel.requested()) {
        rt.on_cancel = null;
        cont.func.?(cont.ctx, rt, .{});
    };
    // A signal can come after the caller looked at `root_cancel` and before
    // `wake_seq` was read, where its wake-up has no effect: do not wait then.
    const noticed = rt.cancel_noticed;
    rt.cancel_noticed = rt.root_cancel.requested();
    var ran = rt.runDueTimers() or (rt.cancel_noticed and !noticed);
    rt.mutex.lockUncancelable(rt.io);
    var node = rt.head;
    rt.head = null;
    rt.tail = null;
    rt.mutex.unlock(rt.io);
    while (node) |n| {
        node = n.next; // the continuation may free or repost the node
        const cont = n.cont;
        const result = n.result;
        const dispose = n.dispose;
        if (cont.func) |f| f(cont.ctx, rt, result);
        if (result.free) |free| if (result.data) |d| free(d, rt.gpa);
        if (dispose) |d| d(n, rt);
        ran = true;
    }
    if (ran) return rt.refillSpares();
    const timeout: Io.Timeout = if (rt.nextTimerMs()) |ms|
        .{ .duration = .{ .raw = .fromMilliseconds(@max(ms, 1)), .clock = .awake } }
    else
        .none;
    // Returns at once when `wake_seq` moved since it was read above.
    rt.io.futexWaitTimeout(u32, &rt.wake_seq.raw, seq, timeout) catch {};
}

/// A job is running or a continuation is waiting to run.
pub fn busy(rt: *Runtime) bool {
    if (rt.inflight > 0) return true;
    rt.mutex.lockUncancelable(rt.io);
    defer rt.mutex.unlock(rt.io);
    return rt.head != null;
}

fn runDueTimers(rt: *Runtime) bool {
    if (rt.timers.items.len == 0) return false;
    const now = util.monoMs(rt.io);
    // Timers created by these continuations wait for the next round.
    const limit = rt.next_timer;
    var ran = false;
    while (true) {
        var best: ?usize = null;
        for (rt.timers.items, 0..) |t, i| {
            if (t.due_ms > now or t.id >= limit) continue;
            if (best == null or t.due_ms < rt.timers.items[best.?].due_ms) best = i;
        }
        const t = rt.timers.orderedRemove(best orelse return ran);
        if (t.cont.func) |f| f(t.cont.ctx, rt, .{});
        ran = true;
    }
}

fn nextTimerMs(rt: *Runtime) ?i64 {
    var best: ?i64 = null;
    for (rt.timers.items) |t| best = @min(best orelse t.due_ms, t.due_ms);
    return (best orelse return null) - util.monoMs(rt.io);
}

fn recycle(node: *Node, rt: *Runtime) void {
    rt.mutex.lockUncancelable(rt.io);
    defer rt.mutex.unlock(rt.io);
    node.next = rt.spare;
    rt.spare = node;
    rt.spare_count += 1;
}

fn takeSpare(rt: *Runtime) ?*Node {
    rt.mutex.lockUncancelable(rt.io);
    defer rt.mutex.unlock(rt.io);
    const node = rt.spare orelse return null;
    rt.spare = node.next;
    rt.spare_count -= 1;
    return node;
}

fn addSpare(rt: *Runtime) error{OutOfMemory}!void {
    const node = try rt.gpa.create(Node);
    recycle(node, rt);
}

fn refillSpares(rt: *Runtime) void {
    while (rt.spare_count < spare_target) rt.addSpare() catch return;
}

fn freeSpares(rt: *Runtime) void {
    while (rt.spare) |n| {
        rt.spare = n.next;
        rt.gpa.destroy(n);
    }
}

// ---- tests ------------------------------------------------------------------

/// A runtime for tests in this and other files.
pub const Testing = struct {
    rt: *Runtime,
    env: *std.process.Environ.Map,

    pub fn init() !Testing {
        const env = try std.testing.allocator.create(std.process.Environ.Map);
        errdefer std.testing.allocator.destroy(env);
        env.* = .init(std.testing.allocator);
        return .{ .rt = try .init(std.testing.allocator, std.testing.io, .{ .env = env }), .env = env };
    }

    pub fn deinit(t: Testing) void {
        t.rt.deinit();
        t.env.deinit();
        std.testing.allocator.destroy(t.env);
    }
};

const Recorder = struct {
    log: std.ArrayList(u8) = .empty,
    want: usize,
    done: bool = false,
    /// How many results arrived; jobs may read it.
    count: std.atomic.Value(usize) = .init(0),

    fn cont(r: *Recorder) Cont {
        return .{ .ctx = r, .func = on };
    }
    fn on(ctx: ?*anyopaque, _: *Runtime, result: Result) void {
        const r: *Recorder = @ptrCast(@alignCast(ctx.?));
        r.log.appendSlice(std.testing.allocator, if (result.text.len > 0) result.text else "t") catch {};
        r.done = r.log.items.len >= r.want;
        _ = r.count.fetchAdd(1, .release);
    }
};

test "runtime: jobs return arena data in order of completion" {
    const t: Testing = try .init();
    defer t.deinit();
    var r: Recorder = .{ .want = 3 };
    defer r.log.deinit(std.testing.allocator);
    const job = struct {
        /// Completes once `after` results arrived, or late if they never do.
        fn run(arena: Allocator, p: struct { io: Io, count: *const std.atomic.Value(usize), after: usize, text: []const u8 }) Result {
            const end = util.monoMs(p.io) + 10_000;
            while (p.count.load(.acquire) < p.after and util.monoMs(p.io) < end) Io.sleep(p.io, .fromMilliseconds(1), .awake) catch {};
            return .{ .text = arena.dupe(u8, p.text) catch "!" };
        }
    }.run;
    try t.rt.spawn(r.cont(), job, .{ .io = t.rt.io, .count = &r.count, .after = 2, .text = "c" });
    try t.rt.spawn(r.cont(), job, .{ .io = t.rt.io, .count = &r.count, .after = 1, .text = "b" });
    t.rt.complete(r.cont(), .{ .text = "a" });
    t.rt.pumpUntil(&r.done);
    try std.testing.expectEqualStrings("abc", r.log.items);
}

test "runtime: result data is freed after the continuation" {
    const t: Testing = try .init();
    defer t.deinit();
    const S = struct {
        seen: u32 = 0,
        done: bool = false,
        fn on(ctx: ?*anyopaque, _: *Runtime, res: Result) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.seen = @as(*u32, @ptrCast(@alignCast(res.data.?))).*;
            s.done = true;
        }
        fn free(p: *anyopaque, gpa: Allocator) void {
            gpa.destroy(@as(*u32, @ptrCast(@alignCast(p))));
        }
    };
    var s: S = .{};
    const v = try std.testing.allocator.create(u32);
    v.* = 7;
    t.rt.complete(.{ .ctx = &s, .func = S.on }, .{ .data = v, .free = S.free });
    t.rt.pumpUntil(&s.done);
    try std.testing.expectEqual(7, s.seen);
}

test "runtime: timers fire in order and can be canceled" {
    const t: Testing = try .init();
    defer t.deinit();
    var a: Recorder = .{ .want = 1 };
    defer a.log.deinit(std.testing.allocator);
    var b: Recorder = .{ .want = 1 };
    defer b.log.deinit(std.testing.allocator);
    var never: Recorder = .{ .want = 1 };
    _ = try t.rt.after(40, b.cont());
    const id = try t.rt.after(1, never.cont());
    _ = try t.rt.after(5, a.cont());
    t.rt.cancelTimer(id);
    const start = util.monoMs(t.rt.io);
    t.rt.pumpUntil(&a.done);
    try std.testing.expect(!b.done);
    t.rt.pumpUntil(&b.done);
    try std.testing.expect(util.monoMs(t.rt.io) - start >= 39);
    try std.testing.expect(!never.done);
}

test "runtime: deinit cancels and joins running jobs" {
    const t: Testing = try .init();
    var r: Recorder = .{ .want = 1 };
    defer r.log.deinit(std.testing.allocator);
    try t.rt.spawn(r.cont(), struct {
        fn run(_: Allocator, rt: *Runtime) Result {
            rt.root_cancel.sleep(rt.io, 60_000) catch return .{ .ok = false, .text = "canceled" };
            return .{};
        }
    }.run, t.rt);
    _ = try t.rt.after(60_000, r.cont());
    t.deinit();
    try std.testing.expectEqualStrings("canceled", r.log.items);
}

test "runtime: a cancellation just before the wait is not slept through" {
    const t: Testing = try .init();
    defer t.deinit();
    var late: Recorder = .{ .want = 1 };
    defer late.log.deinit(std.testing.allocator);
    _ = try t.rt.after(2_000, late.cont()); // ends the test if it fails
    // As the signal handler does it, after the caller checked the token.
    t.rt.root_cancel.set();
    t.rt.wake();
    const start = util.monoMs(t.rt.io);
    t.rt.pumpOnce();
    try std.testing.expect(util.monoMs(t.rt.io) - start < 1_000);
}

test "runtime: idle waiting uses almost no CPU" {
    const t: Testing = try .init();
    defer t.deinit();
    var r: Recorder = .{ .want = 1 };
    defer r.log.deinit(std.testing.allocator);
    _ = try t.rt.after(1_000, r.cont());
    var turns: usize = 0;
    while (!r.done) : (turns += 1) t.rt.pumpOnce();
    // One wait, one timer run; allow a few spurious wake-ups.
    try std.testing.expect(turns < 10);
}

test "runtime: many concurrent completions are not lost" {
    const t: Testing = try .init();
    defer t.deinit();
    var r: Recorder = .{ .want = 200 };
    defer r.log.deinit(std.testing.allocator);
    for (0..200) |_| try t.rt.spawn(r.cont(), struct {
        fn run(_: Allocator, _: void) Result {
            return .{ .text = "x" };
        }
    }.run, {});
    t.rt.pumpUntil(&r.done);
    try std.testing.expectEqual(200, r.log.items.len);
}
