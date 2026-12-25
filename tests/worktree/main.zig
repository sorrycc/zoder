//! Lets `run.sh` call `agent/worktree.zig`. Never part of the product.
//!
//!   worktree-probe create <cwd> <agent id> <session> [settings JSON] [project root] [type]
//!   worktree-probe hold   <cwd> <agent id> <session>     until stdin ends
//!   worktree-probe cancel <cwd> <agent id> <session> <ms>
//!   worktree-probe reopen|check|remove <path> <session> [file that Write wrote]
//!   worktree-probe sweep  <cwd> <hours that passed>
//!   worktree-probe many   <cwd> <count> <first digit of the ids>
//!   worktree-probe race   <cwd> <rounds>
//!   worktree-probe main-create <cwd> <slug> <session> [settings JSON]
//!   worktree-probe main-attach <target> <current_cwd> <original_cwd> <session> [active_wt]
//!   worktree-probe main-inspect <path> <base> [created_branch]
//!   worktree-probe main-remove <path> <created_branch> <base> <original_cwd> <session> <force:0|1>
//!   worktree-probe main-deactivate <path> <session>
//!   worktree-probe main-release <path> <session>
//!
//! Prints `key=value` lines. Exit code 1 for a refusal, with `error=`.

const std = @import("std");
const q = @import("qodercli");
const worktree = q.worktree;
const Allocator = std.mem.Allocator;

const never: q.Cancel = .{};

const Probe = struct {
    a: Allocator,
    gpa: Allocator,
    h: worktree.Host,
    out: *std.Io.Writer,

    fn options(p: *Probe, args: []const []const u8) !worktree.CreateOptions {
        const settings: worktree.Settings = if (args.len > 3 and args[3].len > 0) try .from(p.a, try q.json.parse(p.a, args[3])) else .{};
        return .{
            .cwd = args[0],
            .agent_id = args[1],
            .session_id = args[2],
            .settings = settings,
            .project_root = if (args.len > 4 and args[4].len > 0) args[4] else args[0],
            .agent_type = if (args.len > 5) args[5] else "general-purpose",
        };
    }

    fn show(p: *Probe, w: *const worktree.Worktree) !void {
        try p.out.print("root={s}\ncwd={s}\nbranch={s}\nbase={s}\nref={s}\nmain={s}\nsource={s}\ndiffers={}\nunignored={}\nsubdir_missing={}\nsubmodules={}\nlinks={s}\nmore={s}\n", .{
            w.root,    w.cwd,       w.branch(),       w.base(),         w.base_ref,                            w.mainRoot(),                             w.sourceRoot(),
            w.differs, w.unignored, w.subdir_missing, w.has_submodules, try std.mem.join(p.a, ",", w.links()), try std.mem.join(p.a, ",", w.more_roots),
        });
        for (w.warnings) |x| try p.out.print("warning={s}\n", .{x});
        try p.out.flush();
    }

    fn refused(p: *Probe, e: anyerror, diag: []const u8) !u8 {
        try p.out.print("error={t}\ndiag={s}\n", .{ e, diag });
        return 1;
    }

    fn run(p: *Probe, command: []const u8, args: []const []const u8) !u8 {
        const is = struct {
            fn is(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.is;
        var diag: []const u8 = "";
        if (is(command, "create") or is(command, "hold")) {
            var w = worktree.create(p.a, p.h, try p.options(args), &never, &diag) catch |e| return p.refused(e, diag);
            try p.show(&w);
            if (is(command, "hold")) {
                var buf: [64]u8 = undefined;
                var in = std.Io.File.stdin().readerStreaming(p.h.io, &buf);
                _ = in.interface.discardRemaining() catch {};
            }
            worktree.close(p.a, p.h, &w);
            return 0;
        }
        if (is(command, "cancel")) {
            var cancel: q.Cancel = .{};
            const Later = struct {
                fn set(c: *q.Cancel, io: std.Io, ms: u32) void {
                    std.Io.sleep(io, .fromMilliseconds(ms), .awake) catch {};
                    c.set();
                }
            };
            const t = try std.Thread.spawn(.{}, Later.set, .{ &cancel, p.h.io, try std.fmt.parseInt(u32, args[3], 10) });
            defer t.join();
            var w = worktree.create(p.a, p.h, try p.options(args[0..3]), &cancel, &diag) catch |e| return p.refused(e, diag);
            try p.show(&w);
            worktree.close(p.a, p.h, &w);
            return 0;
        }
        if (is(command, "sweep")) {
            const hours = try std.fmt.parseInt(i64, args[1], 10);
            worktree.sweep(p.a, p.h, args[0], std.Io.Clock.real.now(p.h.io).toMilliseconds() + hours * 3_600_000);
            return 0;
        }
        if (is(command, "many")) return p.many(args[0], try std.fmt.parseInt(usize, args[1], 10), args[2]);
        if (is(command, "race")) return p.race(args[0], try std.fmt.parseInt(usize, args[1], 10));
        if (is(command, "main-create")) {
            const settings: worktree.Settings = if (args.len > 3 and args[3].len > 0) try .from(p.a, try q.json.parse(p.a, args[3])) else .{};
            const info = worktree.createMain(p.a, p.h, .{
                .original_cwd = args[0],
                .slug = args[1],
                .session_id = args[2],
                .settings = settings,
            }, &never, &diag) catch |e| return p.refused(e, diag);
            try p.out.print("root={s}\ncwd={s}\nbranch={s}\ncreated_branch={s}\nbase={s}\nlifecycle={t}\ncreated={}\nbranch_existed={}\n", .{
                info.path,
                info.worktree_cwd,
                info.worktree_branch orelse "",
                info.created_branch orelse "",
                info.original_head_commit orelse "",
                info.lifecycle,
                info.created,
                info.branch_existed,
            });
            return 0;
        }
        if (is(command, "main-attach")) {
            const info = worktree.attachMain(p.a, p.h, .{
                .target_path = args[0],
                .current_cwd = args[1],
                .original_cwd = args[2],
                .session_id = args[3],
                .active_worktree_path = if (args.len > 4 and args[4].len > 0) args[4] else null,
            }, &never, &diag) catch |e| return p.refused(e, diag);
            try p.out.print("root={s}\ncwd={s}\nbranch={s}\nlifecycle={t}\n", .{
                info.path,
                info.worktree_cwd,
                info.worktree_branch orelse "",
                info.lifecycle,
            });
            return 0;
        }
        if (is(command, "main-inspect")) {
            const base_opt: ?[]const u8 = if (args.len > 1 and args[1].len > 0) args[1] else null;
            const created_br: ?[]const u8 = if (args.len > 2 and args[2].len > 0) args[2] else null;
            const writes: worktree.MainWrites = if (args.len > 3) .{ .paths = args[3..] } else .{};
            const insp = try worktree.inspectMain(p.a, p.h, args[0], base_opt, created_br, &.{}, writes);
            if (insp.changed_files) |cf| try p.out.print("files={d}\n", .{cf}) else try p.out.writeAll("files=null\n");
            if (insp.commits) |cm| try p.out.print("commits={d}\n", .{cm}) else try p.out.writeAll("commits=null\n");
            if (insp.ignored_files) |ig| {
                try p.out.print("ignored_count={d}\n", .{ig.len});
                try p.out.print("ignored={s}\n", .{try std.mem.join(p.a, ",", ig)});
            } else {
                try p.out.writeAll("ignored_count=null\n");
            }
            return 0;
        }
        if (is(command, "main-remove")) {
            const created_br: ?[]const u8 = if (args[1].len > 0) args[1] else null;
            const base_opt: ?[]const u8 = if (args[2].len > 0) args[2] else null;
            const force = std.mem.eql(u8, args[5], "1");
            const writes: worktree.MainWrites = if (args.len > 6) .{ .paths = args[6..] } else .{};
            const rm = try worktree.removeMain(p.a, p.h, args[0], created_br, base_opt, args[3], args[4], force, &.{}, writes);
            switch (rm) {
                .removed => try p.out.writeAll("status=removed\n"),
                .not_owner => try p.out.writeAll("status=not_owner\n"),
                .failed => |msg| try p.out.print("status=failed\nmessage={s}\n", .{msg}),
                .partial => |pr| try p.out.print("status=partial\ncheckout_removed={}\nkept_branch={s}\nmessage={s}\n", .{
                    pr.checkout_removed,
                    pr.kept_branch orelse "",
                    pr.message,
                }),
            }
            return 0;
        }
        if (is(command, "main-deactivate")) {
            worktree.deactivateMainOwner(p.a, p.h, args[0], args[1], false);
            return 0;
        }
        if (is(command, "main-release")) {
            worktree.releaseMainOwner(p.a, p.h, args[0], args[1], false);
            return 0;
        }
        var w = worktree.reopen(p.a, p.h, .{ .path = args[0], .session_id = args[1] }, &never, &diag) catch |e| return p.refused(e, diag);
        defer worktree.close(p.a, p.h, &w);
        if (args.len > 2) w.writes = args[2..];
        if (is(command, "reopen")) {
            try p.show(&w);
        } else if (is(command, "check")) {
            switch (worktree.inspect(p.a, p.h, &w)) {
                .unchanged => try p.out.writeAll("unchanged\n"),
                .changed => |r| try p.out.print("changed:{t}\n", .{r}),
                .unknown => |why| try p.out.print("unknown:{s}\n", .{why}),
            }
        } else try p.out.writeAll(if (worktree.removeIfUnchanged(p.a, p.h, &w)) "removed\n" else "kept\n");
        return 0;
    }

    const Job = struct {
        gpa: Allocator,
        h: worktree.Host,
        cwd: []const u8,
        id: [17]u8,
        ok: bool = false,

        fn work(j: *Job) void {
            var arena: std.heap.ArenaAllocator = .init(j.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var diag: []const u8 = "";
            var w = worktree.create(a, j.h, .{ .cwd = j.cwd, .agent_id = &j.id, .agent_type = "general-purpose", .session_id = "s", .project_root = j.cwd }, &never, &diag) catch |e| {
                std.debug.print("{t}: {s}\n", .{ e, diag });
                return;
            };
            j.ok = worktree.inspect(a, j.h, &w) == .unchanged;
            worktree.close(a, j.h, &w);
        }
    };

    fn many(p: *Probe, cwd: []const u8, count: usize, digit: []const u8) !u8 {
        const jobs = try p.a.alloc(Job, count);
        const threads = try p.a.alloc(std.Thread, count);
        for (jobs, 0..) |*j, i| {
            j.* = .{ .gpa = p.gpa, .h = p.h, .cwd = cwd, .id = undefined };
            _ = try std.fmt.bufPrint(&j.id, "a{s}{x:0>15}", .{ digit, i });
        }
        for (jobs, threads) |*j, *t| t.* = try std.Thread.spawn(.{}, Job.work, .{j});
        for (threads) |t| t.join();
        var ok: usize = 0;
        for (jobs) |j| ok += @intFromBool(j.ok);
        try p.out.print("ok={d}\n", .{ok});
        return if (ok == count) 0 else 1;
    }

    /// One thread cleans up while another takes the worktree again and writes.
    fn race(p: *Probe, cwd: []const u8, rounds: usize) !u8 {
        var diag: []const u8 = "";
        var w = worktree.create(p.a, p.h, .{ .cwd = cwd, .agent_id = "affffffffffffffff", .agent_type = "race", .session_id = "s", .project_root = cwd }, &never, &diag) catch |e| return p.refused(e, diag);
        const path = w.rec.path;
        worktree.close(p.a, p.h, &w);
        const Side = struct {
            gpa: Allocator,
            h: worktree.Host,
            path: []const u8,
            removes: bool,
            wrote: bool = false,
            removed: bool = false,

            fn work(s: *@This()) void {
                var arena: std.heap.ArenaAllocator = .init(s.gpa);
                defer arena.deinit();
                const a = arena.allocator();
                var why: []const u8 = "";
                for (0..2_000) |_| {
                    var t = worktree.reopen(a, s.h, .{ .path = s.path, .session_id = "s" }, &never, &why) catch |e| {
                        if (e != error.Busy) {
                            std.debug.print("{t}: {s}\n", .{ e, why });
                            return;
                        }
                        std.Io.sleep(s.h.io, .fromMilliseconds(2), .awake) catch {};
                        continue;
                    };
                    defer worktree.close(a, s.h, &t);
                    if (s.removes) {
                        s.removed = worktree.removeIfUnchanged(a, s.h, &t);
                    } else {
                        const file = std.fs.path.join(a, &.{ t.root, "work" }) catch return;
                        q.util.writeFile(s.h.io, file, "work") catch return;
                        s.wrote = true;
                    }
                    return;
                }
            }
        };
        var removed: usize = 0;
        for (0..rounds) |i| {
            var sides = [_]Side{
                .{ .gpa = p.gpa, .h = p.h, .path = path, .removes = true },
                .{ .gpa = p.gpa, .h = p.h, .path = path, .removes = false },
            };
            const t = try std.Thread.spawn(.{}, Side.work, .{&sides[i % 2]});
            sides[1 - i % 2].work();
            t.join();
            removed += @intFromBool(sides[0].removed);
            const file = try std.fs.path.join(p.a, &.{ path, "work" });
            if (!sides[1].wrote or !q.util.exists(p.h.io, file)) {
                try p.out.print("lost={d}\n", .{i});
                return 1;
            }
            try std.Io.Dir.cwd().deleteFile(p.h.io, file);
        }
        try p.out.print("rounds={d}\nremoved={d}\n", .{ rounds, removed });
        return 0;
    }
};

pub fn main(init: std.process.Init) !u8 {
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buf);
    defer out.interface.flush() catch {};
    const argv = try init.minimal.args.toSlice(a);
    const args = try a.alloc([]const u8, argv.len);
    for (args, argv) |*x, y| x.* = y;
    const p = try q.paths.resolve(a, init.environ_map, null, "/");
    const data: q.paths.DataPaths = try .init(a, p, "/");
    var probe: Probe = .{
        .a = a,
        .gpa = init.gpa,
        .h = .{ .io = init.io, .env = init.environ_map, .data_root = data.root, .config_dir_name = p.dir_name },
        .out = &out.interface,
    };
    return probe.run(args[1], args[2..]);
}
