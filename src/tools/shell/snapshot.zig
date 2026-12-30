//! User shell profile snapshot: captures PATH, functions, aliases, and shell
//! options in a single login-shell start with a time limit and clean fallback.
//! Follows QC `utils/bash/ShellSnapshot.ts`, while keeping secrets out of the
//! capture shell, excluding interactive hooks and unsafe glob/wrapper options,
//! and exposing captured aliases and function names to permission checks.

const Snapshot = @This();

const std = @import("std");
const ids = @import("../../base/ids.zig");
const util = @import("../../base/util.zig");
const child = @import("../../base/child.zig");
const env_mod = @import("../../base/env.zig");
const c = @import("../../runtime/contracts.zig");
const spill = @import("../spill.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_timeout_ms: u64 = 5_000;
const max_meta_bytes: usize = 4 << 20;
const max_path_bytes: usize = 1 << 20;
const snapshot_header = "# zoder-snapshot\n";

pub const Resolved = struct {
    shell: []const u8,
    login_path: ?[]const u8 = null,
    snapshot_path: ?[]const u8 = null,
    profile: c.ShellProfile = .{},
};

const CacheEntry = struct {
    shell_env: []const u8,
    home_env: []const u8,
    path_env: ?[]const u8,
    hide_path: bool,
    shell: []const u8,
    login_path: ?[]const u8,
    snapshot_path: ?[]const u8,
    aliases: []const c.ShellProfile.Alias,
    functions: []const []const u8,
};

mu: Io.Mutex = .init,
arena: ?std.heap.ArenaAllocator = null,
entry: ?CacheEntry = null,
timeout_ms: u64 = default_timeout_ms,
cleaned_stale: bool = false,

/// Removes any snapshot file on disk and frees cached metadata.
pub fn deinit(s: *Snapshot, io: Io) void {
    s.mu.lockUncancelable(io);
    defer s.mu.unlock(io);
    s.clearLocked(io);
}

fn clearLocked(s: *Snapshot, io: Io) void {
    if (s.entry) |e| {
        if (e.snapshot_path) |p| Io.Dir.cwd().deleteFile(io, p) catch {};
    }
    s.entry = null;
    if (s.arena) |*ar| {
        ar.deinit();
        s.arena = null;
    }
}

/// Best-effort non-blocking snapshot file deletion for fast-exit paths where
/// background workers may still hold the lock or read the cached arena.
pub fn cleanupFile(s: *Snapshot, io: Io) void {
    if (!s.mu.tryLock()) return;
    defer s.mu.unlock(io);
    if (s.entry) |e| {
        if (e.snapshot_path) |p| Io.Dir.cwd().deleteFile(io, p) catch {};
    }
}

/// Non-blocking lookup of the cached profile for main-thread callers (such as
/// `Bash.traits`). Returns an empty profile if no snapshot has been captured or
/// if a capture is currently in progress.
pub fn cachedProfile(s: *Snapshot, io: Io, a: Allocator) Allocator.Error!c.ShellProfile {
    if (!s.mu.tryLock()) return .{};
    defer s.mu.unlock(io);
    const e = s.entry orelse return .{};
    return cloneProfile(a, e.aliases, e.functions);
}

/// Resolves the shell binary, captured login PATH, snapshot file path, and
/// alias/function metadata. Captures at most once per `(SHELL, HOME, PATH, hide_path)`
/// key across concurrent callers.
pub fn resolve(
    s: *Snapshot,
    gpa: Allocator,
    a: Allocator,
    io: Io,
    base_env: *const std.process.Environ.Map,
    env_opts: env_mod.Options,
    data_root: []const u8,
    cwd: []const u8,
) Allocator.Error!Resolved {
    const shell_env = util.getenv(base_env, "SHELL");
    const home_env = util.getenv(base_env, "HOME");
    const path_env = base_env.get("PATH");
    const hide_path = isHiddenKey(env_opts.hidden, "PATH");

    s.mu.lockUncancelable(io);
    defer s.mu.unlock(io);

    if (!s.cleaned_stale) {
        s.cleaned_stale = true;
        cleanupStale(a, io, data_root);
    }

    if (s.entry) |e| {
        if (sameKey(e, shell_env, home_env, path_env, hide_path)) {
            return cloneResolved(a, e);
        }
    }

    var next_arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer next_arena.deinit();
    const ca = next_arena.allocator();

    const shell = try findShell(ca, io, base_env);
    const captured = try capture(ca, io, shell, base_env, env_opts, data_root, cwd, hide_path, s.timeout_ms);
    errdefer if (captured.snapshot_path) |p| Io.Dir.cwd().deleteFile(io, p) catch {};

    const next_entry: CacheEntry = .{
        .shell_env = try ca.dupe(u8, shell_env),
        .home_env = try ca.dupe(u8, home_env),
        .path_env = if (path_env) |p| try ca.dupe(u8, p) else null,
        .hide_path = hide_path,
        .shell = shell,
        .login_path = captured.login_path,
        .snapshot_path = captured.snapshot_path,
        .aliases = captured.aliases,
        .functions = captured.functions,
    };

    const result = try cloneResolved(a, next_entry);
    s.clearLocked(io);
    s.arena = next_arena;
    s.entry = next_entry;
    return result;
}

fn sameKey(e: CacheEntry, shell_env: []const u8, home_env: []const u8, path_env: ?[]const u8, hide_path: bool) bool {
    if (e.hide_path != hide_path) return false;
    if (!std.mem.eql(u8, e.shell_env, shell_env) or !std.mem.eql(u8, e.home_env, home_env)) return false;
    return if (e.path_env) |ep|
        (if (path_env) |p| std.mem.eql(u8, ep, p) else false)
    else
        path_env == null;
}

fn cloneProfile(a: Allocator, aliases: []const c.ShellProfile.Alias, functions: []const []const u8) Allocator.Error!c.ShellProfile {
    const out_aliases = try a.alloc(c.ShellProfile.Alias, aliases.len);
    for (out_aliases, aliases) |*dst, src| {
        dst.* = .{ .name = try a.dupe(u8, src.name), .value = try a.dupe(u8, src.value) };
    }
    const out_funcs = try a.alloc([]const u8, functions.len);
    for (out_funcs, functions) |*dst, src| dst.* = try a.dupe(u8, src);
    return .{ .aliases = out_aliases, .functions = out_funcs };
}

fn cloneResolved(a: Allocator, e: CacheEntry) Allocator.Error!Resolved {
    return .{
        .shell = try a.dupe(u8, e.shell),
        .login_path = if (e.login_path) |p| try a.dupe(u8, p) else null,
        .snapshot_path = if (e.snapshot_path) |p| try a.dupe(u8, p) else null,
        .profile = try cloneProfile(a, e.aliases, e.functions),
    };
}

pub fn isHiddenKey(hidden: []const []const u8, key: []const u8) bool {
    for (hidden) |k| if (std.ascii.eqlIgnoreCase(k, key)) return true;
    return false;
}

/// `SHELL` when it is bash or zsh, else the first of them in the usual places.
pub fn findShell(a: Allocator, io: Io, env: *const std.process.Environ.Map) Allocator.Error![]const u8 {
    const own = util.getenv(env, "SHELL");
    const name = util.basename(own);
    const supported = own.len > 0 and own[0] == '/' and (std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "zsh"));
    if (supported) if (Io.Dir.cwd().access(io, own, .{ .execute = true })) |_| return try a.dupe(u8, own) else |_| {};
    const names: [2][]const u8 = if (supported and name[0] == 'b') .{ "bash", "zsh" } else .{ "zsh", "bash" };
    for (names) |n| for ([_][]const u8{ "/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin" }) |dir| {
        const file = try std.fs.path.join(a, &.{ dir, n });
        if (Io.Dir.cwd().access(io, file, .{ .execute = true })) |_| return file else |_| {}
    };
    return "/bin/sh";
}

fn quoted(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "'{s}'", .{try std.mem.replaceOwned(u8, a, s, "'", "'\\''")});
}

/// Removes leftover zoder-owned snapshot and capture files in
/// `<data_root>/shell-snapshots/` whose owning process is provably dead
/// (`kill(pid, 0)` returns `ESRCH`). Never touches live processes, files of
/// this process, symlinks, QC snapshots, or any file not created by zoder.
pub fn cleanupStale(a: Allocator, io: Io, data_root: []const u8) void {
    const snap_dir = std.fs.path.join(a, &.{ data_root, "shell-snapshots" }) catch return;
    defer a.free(snap_dir);
    var dir = Io.Dir.cwd().openDir(io, snap_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    const self_pid: i64 = @intCast(std.c.getpid());
    var stale: std.ArrayList([]const u8) = .empty;
    defer {
        for (stale.items) |name| a.free(name);
        stale.deinit(a);
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file and e.kind != .unknown) continue;
        const owned = parseOwnedName(e.name) orelse continue;
        if (owned.pid == self_pid) continue;
        if (!isPidProvablyDead(owned.pid)) continue;
        const st = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file) continue;
        if (owned.is_snapshot and st.size > 0) {
            const f = dir.openFile(io, e.name, .{}) catch continue;
            defer f.close(io);
            var hdr: [snapshot_header.len]u8 = undefined;
            const n = f.readPositionalAll(io, &hdr, 0) catch continue;
            if (n < snapshot_header.len or !std.mem.eql(u8, hdr[0..snapshot_header.len], snapshot_header)) continue;
        }
        const duped = a.dupe(u8, e.name) catch return;
        stale.append(a, duped) catch {
            a.free(duped);
            return;
        };
    }
    for (stale.items) |name| dir.deleteFile(io, name) catch {};
}

const OwnedFile = struct {
    pid: i64,
    is_snapshot: bool,
};

fn parseOwnedName(name: []const u8) ?OwnedFile {
    if (std.mem.startsWith(u8, name, "zoder-snapshot-") and std.mem.endsWith(u8, name, ".sh")) {
        const inner = name["zoder-snapshot-".len .. name.len - ".sh".len];
        const dash1 = std.mem.findScalar(u8, inner, '-') orelse return null;
        const pid = std.fmt.parseInt(i64, inner[0..dash1], 10) catch return null;
        if (pid <= 0) return null;
        const rest = inner[dash1 + 1 ..];
        const dash2 = std.mem.findScalar(u8, rest, '-') orelse return null;
        const shell_name = rest[0..dash2];
        if (!std.mem.eql(u8, shell_name, "zsh") and !std.mem.eql(u8, shell_name, "bash")) return null;
        const uuid = rest[dash2 + 1 ..];
        if (!ids.isUuid(uuid)) return null;
        return .{ .pid = pid, .is_snapshot = true };
    }
    if (std.mem.startsWith(u8, name, "zoder-capture-")) {
        const rest_all = name["zoder-capture-".len..];
        const ext_len: usize = if (std.mem.endsWith(u8, rest_all, ".script"))
            ".script".len
        else if (std.mem.endsWith(u8, rest_all, ".path"))
            ".path".len
        else if (std.mem.endsWith(u8, rest_all, ".meta"))
            ".meta".len
        else if (std.mem.endsWith(u8, rest_all, ".tmp"))
            ".tmp".len
        else
            return null;
        const inner = rest_all[0 .. rest_all.len - ext_len];
        const dash = std.mem.findScalar(u8, inner, '-') orelse return null;
        const pid = std.fmt.parseInt(i64, inner[0..dash], 10) catch return null;
        if (pid <= 0) return null;
        const uuid = inner[dash + 1 ..];
        if (!ids.isUuid(uuid)) return null;
        return .{ .pid = pid, .is_snapshot = false };
    }
    return null;
}

/// Returns true only when `pid` is provably dead (POSIX `kill(pid, 0)` returns `ESRCH`).
/// Any other outcome (`0`, `EPERM`, out-of-range PID) fails closed as not dead.
fn isPidProvablyDead(pid: i64) bool {
    if (pid <= 0) return false;
    const p: std.c.pid_t = std.math.cast(std.c.pid_t, pid) orelse return false;
    const r = std.c.kill(p, @fromBackingInt(@intCast(0)));
    if (r == 0) return false;
    return std.c.errno(r) == .SRCH;
}

const Captured = struct {
    login_path: ?[]const u8 = null,
    snapshot_path: ?[]const u8 = null,
    aliases: []const c.ShellProfile.Alias = &.{},
    functions: []const []const u8 = &.{},
};

fn capture(
    a: Allocator,
    io: Io,
    shell: []const u8,
    base_env: *const std.process.Environ.Map,
    env_opts: env_mod.Options,
    data_root: []const u8,
    cwd: []const u8,
    hide_path: bool,
    timeout_ms: u64,
) Allocator.Error!Captured {
    const name = util.basename(shell);
    const is_zsh = std.mem.eql(u8, name, "zsh");
    const is_bash = std.mem.eql(u8, name, "bash");
    if (!is_zsh and !is_bash) return .{};

    var probe_opts = env_opts;
    probe_opts.extra = &.{};
    probe_opts.clean_git = false;
    var probe_env = try env_mod.filter(a, base_env, probe_opts);
    try probe_env.put("SHELL", shell);
    try probe_env.put("GIT_EDITOR", "true");

    const snap_dir = try std.fs.path.join(a, &.{ data_root, "shell-snapshots" });
    spill.createPrivateDir(io, snap_dir) catch return .{};

    const pid: i64 = @intCast(std.c.getpid());
    const tag = ids.newUuid(io);
    const script_path = try std.fmt.allocPrint(a, "{s}/zoder-capture-{d}-{s}.script", .{ snap_dir, pid, &tag });
    const path_out = try std.fmt.allocPrint(a, "{s}/zoder-capture-{d}-{s}.path", .{ snap_dir, pid, &tag });
    const meta_out = try std.fmt.allocPrint(a, "{s}/zoder-capture-{d}-{s}.meta", .{ snap_dir, pid, &tag });
    const tmp_out = try std.fmt.allocPrint(a, "{s}/zoder-capture-{d}-{s}.tmp", .{ snap_dir, pid, &tag });
    const snapshot_path = try std.fmt.allocPrint(a, "{s}/zoder-snapshot-{d}-{s}-{s}.sh", .{ snap_dir, pid, name, &tag });
    defer Io.Dir.cwd().deleteFile(io, script_path) catch {};
    defer Io.Dir.cwd().deleteFile(io, path_out) catch {};
    defer Io.Dir.cwd().deleteFile(io, meta_out) catch {};
    defer Io.Dir.cwd().deleteFile(io, tmp_out) catch {};

    // Pre-create snapshot file exclusively with mode 0600 so it cannot follow a
    // symlink or inherit a permissive umask.
    {
        const f = Io.Dir.cwd().createFile(io, snapshot_path, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch return .{};
        f.close(io);
    }
    var keep_snapshot = false;
    defer if (!keep_snapshot) Io.Dir.cwd().deleteFile(io, snapshot_path) catch {};

    const home = probe_env.get("HOME") orelse "";
    const rc_path: ?[]const u8 = if (home.len > 0) blk: {
        const rc = try std.fs.path.join(a, &.{ home, if (is_zsh) ".zshrc" else ".bashrc" });
        break :blk if (util.exists(io, rc)) rc else null;
    } else null;

    const script_body = try buildCaptureScript(a, is_zsh, rc_path, snapshot_path, if (hide_path) null else path_out, meta_out, tmp_out);
    {
        const sf = Io.Dir.cwd().createFile(io, script_path, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch return .{};
        defer sf.close(io);
        sf.writeStreamingAll(io, script_body) catch return .{};
    }

    const spawn_cmd = try std.fmt.allocPrint(a, "source {s}", .{try quoted(a, script_path)});
    var ch = child.start(a, .{
        .argv = &.{ shell, "-c", "-l", spawn_cmd },
        .env = &probe_env,
        .cwd = cwd,
    }) catch return .{};
    defer ch.closeAll();
    child.closeFd(&ch.stdin);

    const start_ms = util.monoMs(io);
    var timed_out = false;
    var sink: [4096]u8 = undefined;
    while (true) {
        if (child.leaderGone(ch.pid)) break;
        if (util.monoMs(io) - start_ms >= timeout_ms) {
            timed_out = true;
            break;
        }
        _ = child.wait(&ch, false, 25);
        for ([_]*child.Fd{ &ch.stdout, &ch.stderr }) |fd| {
            if (fd.* < 0) continue;
            switch (child.read(fd.*, &sink)) {
                .bytes, .again => {},
                .closed => child.closeFd(fd),
            }
        }
        if (ch.stdout < 0 and ch.stderr < 0) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    if (timed_out) {
        child.killGroup(io, ch.pid, 0);
        _ = child.reap(ch.pid);
        return .{};
    }
    const status = child.reap(ch.pid);
    if (status.signal != null or status.code != 0) return .{};

    const st = Io.Dir.cwd().statFile(io, snapshot_path, .{}) catch return .{};
    if (st.kind != .file or st.size == 0) return .{};

    const login_path = if (!hide_path) util.readFile(a, io, path_out, max_path_bytes) else null;
    const meta_raw = util.readFile(a, io, meta_out, max_meta_bytes) orelse "";
    const parsed_meta = try parseMeta(a, is_zsh, meta_raw);

    keep_snapshot = true;
    return .{
        .login_path = login_path,
        .snapshot_path = snapshot_path,
        .aliases = parsed_meta.aliases,
        .functions = parsed_meta.functions,
    };
}

fn buildCaptureScript(
    a: Allocator,
    is_zsh: bool,
    rc_path: ?[]const u8,
    snapshot_path: []const u8,
    path_out: ?[]const u8,
    meta_out: []const u8,
    tmp_out: []const u8,
) Allocator.Error![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    const q_snap = try quoted(a, snapshot_path);
    const q_meta = try quoted(a, meta_out);
    const q_tmp = try quoted(a, tmp_out);

    if (rc_path) |rc| {
        try buf.print(a, "source {s} < /dev/null >/dev/null 2>&1 || true\n", .{try quoted(a, rc)});
    }
    // Disable errexit/errreturn/nounset after sourcing user rc files so an empty
    // compgen/typeset or unset variable never aborts capture (these options are
    // excluded from the snapshot anyway).
    if (is_zsh) {
        try buf.appendSlice(a, "setopt NO_ERR_EXIT NO_ERR_RETURN NO_UNSET 2>/dev/null || true\n");
    } else {
        try buf.appendSlice(a, "set +e +u 2>/dev/null || true\n");
    }
    if (path_out) |po| {
        try buf.print(a, "builtin printf '%s' \"$PATH\" >| {s}\n", .{try quoted(a, po)});
    }

    try buf.print(a, "builtin printf '# zoder-snapshot\\nunalias -a 2>/dev/null || true\\n' >| {s}\n", .{q_snap});
    try buf.print(a, ": >| {s}\n", .{q_meta});

    if (is_zsh) {
        try buf.print(a,
            \\builtin typeset -f >/dev/null 2>&1 || true
            \\builtin printf '# Functions\n' >> {s}
            \\if zmodload zsh/parameter 2>/dev/null; then
            \\  for __z_fn in ${{(ok)functions}}; do
            \\    case "$__z_fn" in
            \\      ''|_|_[^_]*|chpwd|precmd|preexec|zshexit|zshaddhistory|periodic|command_not_found_handler|command_not_found_handle) continue ;;
            \\    esac
            \\    builtin printf 'F\t%s\0' "$__z_fn" >> {s}
            \\    builtin typeset -f -- "$__z_fn" >> {s}
            \\  done
            \\else
            \\  builtin typeset +f >| {s} || true
            \\  while IFS= builtin read -r __z_fn; do
            \\    case "$__z_fn" in
            \\      ''|_|_[^_]*|chpwd|precmd|preexec|zshexit|zshaddhistory|periodic|command_not_found_handler|command_not_found_handle) continue ;;
            \\    esac
            \\    builtin printf 'F\t%s\0' "$__z_fn" >> {s}
            \\    builtin typeset -f -- "$__z_fn" >> {s}
            \\  done < {s}
            \\fi
            \\unset __z_fn
            \\builtin printf '# Shell Options\n' >> {s}
            \\builtin setopt >| {s} || true
            \\__z_n=0
            \\while IFS= builtin read -r __z_opt; do
            \\  case "$__z_opt" in
            \\    ''|errexit|err_exit|errreturn|err_return|nounset|no_unset|xtrace|verbose|posix*|restricted|monitor|interactive|login|shinstdin|allexport|privileged|extendedglob|extended_glob|bareglobqual|bare_glob_qual|kshglob|ksh_glob|globsubst|glob_subst) continue ;;
            \\  esac
            \\  builtin printf 'setopt %s\n' "$__z_opt" >> {s}
            \\  __z_n=$((__z_n + 1))
            \\  [ "$__z_n" -ge 1000 ] && break
            \\done < {s}
            \\unset __z_opt __z_n
            \\builtin printf '# Aliases\n' >> {s}
            \\if zmodload zsh/parameter 2>/dev/null; then
            \\  __z_n=0
            \\  for __z_k in ${{(ok)aliases}}; do
            \\    builtin printf 'alias -- %q=%q\n' "$__z_k" "${{aliases[$__z_k]}}" >> {s}
            \\    builtin printf 'A\t%s\t%s\0' "$__z_k" "${{aliases[$__z_k]}}" >> {s}
            \\    __z_n=$((__z_n + 1))
            \\    [ "$__z_n" -ge 1000 ] && break
            \\  done
            \\  unset __z_k __z_n
            \\fi
            \\
        , .{ q_snap, q_meta, q_snap, q_tmp, q_meta, q_snap, q_tmp, q_snap, q_tmp, q_snap, q_tmp, q_snap, q_snap, q_meta });
    } else {
        try buf.print(a,
            \\builtin declare -f >/dev/null 2>&1 || true
            \\builtin printf '# Functions\n' >> {s}
            \\builtin compgen -A function >| {s} || true
            \\while IFS= builtin read -r __z_fn; do
            \\  case "$__z_fn" in
            \\    ''|_|_[^_]*|chpwd|precmd|preexec|zshexit|zshaddhistory|periodic|command_not_found_handler|command_not_found_handle) continue ;;
            \\  esac
            \\  builtin printf 'F\t%s\0' "$__z_fn" >> {s}
            \\  builtin declare -f -- "$__z_fn" >> {s}
            \\done < {s}
            \\unset __z_fn
            \\builtin printf '# Shell Options\n' >> {s}
            \\builtin shopt -p >| {s} || true
            \\while IFS= builtin read -r __z_opt; do
            \\  case "$__z_opt" in
            \\    *' extglob'|*' restricted_shell'|*' login_shell') continue ;;
            \\  esac
            \\  builtin printf '%s\n' "$__z_opt" >> {s}
            \\done < {s}
            \\__z_saved_ifs="$IFS"
            \\IFS=:
            \\for __z_opt in $SHELLOPTS; do
            \\  case "$__z_opt" in
            \\    ''|errexit|nounset|xtrace|verbose|posix|restricted|monitor|interactive|login|allexport|privileged|stdin) continue ;;
            \\  esac
            \\  builtin printf 'set -o %s\n' "$__z_opt" >> {s}
            \\done
            \\IFS="$__z_saved_ifs"
            \\builtin printf 'shopt -s expand_aliases\n' >> {s}
            \\unset __z_opt __z_saved_ifs
            \\builtin printf '# Aliases\n' >> {s}
            \\builtin compgen -A alias >| {s} || true
            \\__z_n=0
            \\while IFS= builtin read -r __z_k; do
            \\  [ -z "$__z_k" ] && continue
            \\  __z_def="$(builtin alias -- "$__z_k" 2>/dev/null)" || continue
            \\  case "$__z_def" in
            \\    alias\ *)
            \\      __z_rest="${{__z_def#alias }}"
            \\      builtin printf 'alias -- %s\n' "$__z_rest" >> {s}
            \\      builtin printf 'B\t%s\0' "$__z_rest" >> {s}
            \\      __z_n=$((__z_n + 1))
            \\      [ "$__z_n" -ge 1000 ] && break
            \\      ;;
            \\  esac
            \\done < {s}
            \\unset __z_k __z_def __z_rest __z_n
            \\
        , .{ q_snap, q_tmp, q_meta, q_snap, q_tmp, q_snap, q_tmp, q_snap, q_tmp, q_snap, q_snap, q_snap, q_tmp, q_snap, q_meta, q_tmp });
    }
    return buf.items;
}

const ParsedMeta = struct {
    aliases: []const c.ShellProfile.Alias,
    functions: []const []const u8,
};

fn parseMeta(a: Allocator, is_zsh: bool, raw: []const u8) Allocator.Error!ParsedMeta {
    _ = is_zsh;
    var aliases: std.ArrayList(c.ShellProfile.Alias) = .empty;
    var funcs: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |rec| {
        if (rec.len < 2 or rec[1] != '\t') continue;
        const body = rec[2..];
        switch (rec[0]) {
            'F' => if (body.len > 0) try funcs.append(a, try a.dupe(u8, body)),
            'A' => {
                const tab = std.mem.findScalar(u8, body, '\t') orelse continue;
                if (tab == 0) continue;
                try aliases.append(a, .{
                    .name = try a.dupe(u8, body[0..tab]),
                    .value = try a.dupe(u8, body[tab + 1 ..]),
                });
            },
            'B' => {
                if (try parseBashAliasAssignment(a, body)) |al| try aliases.append(a, al);
            },
            else => {},
        }
    }
    return .{ .aliases = aliases.items, .functions = funcs.items };
}

/// Parses one bash `alias -p` entry after stripping `"alias "` (e.g. `ll='ls -la'`).
fn parseBashAliasAssignment(a: Allocator, text: []const u8) Allocator.Error!?c.ShellProfile.Alias {
    var rest = text;
    if (std.mem.startsWith(u8, rest, "-- ")) rest = rest[3..];
    const eq = std.mem.findScalar(u8, rest, '=') orelse return null;
    if (eq == 0) return null;
    const name = rest[0..eq];
    const val_raw = rest[eq + 1 ..];
    const decoded = try decodeShellQuoted(a, val_raw);
    return .{ .name = try a.dupe(u8, name), .value = decoded };
}

fn decodeShellQuoted(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var in_single = false;
    while (i < s.len) {
        const ch = s[i];
        if (in_single) {
            if (ch == '\'') {
                in_single = false;
            } else {
                try out.append(a, ch);
            }
            i += 1;
            continue;
        }
        if (ch == '\'') {
            in_single = true;
            i += 1;
        } else if (ch == '\\' and i + 1 < s.len) {
            try out.append(a, s[i + 1]);
            i += 2;
        } else {
            try out.append(a, ch);
            i += 1;
        }
    }
    return out.items;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "shell snapshot: captures PATH, aliases, functions, options and cleans up on deinit" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data_root = try std.fs.path.join(a, &.{ root, "data" });

    try tmp.dir.writeFile(io, .{
        .sub_path = ".zshrc",
        .data =
        \\export PATH="/custom/zsh/bin:$PATH"
        \\alias hi_alias='echo from_zsh_alias'
        \\alias -g GLOBAL_ALIAS='| cat'
        \\hi_fn() { echo from_zsh_fn; }
        \\chpwd() { echo should_not_capture; }
        \\_comp_fn() { echo completion; }
        \\__helper_fn() { echo helper; }
        \\setopt GLOB_DOTS
        \\
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".bashrc",
        .data =
        \\export PATH="/custom/bash/bin:$PATH"
        \\alias hi_alias="echo 'from bash'"
        \\hi_fn() { echo from_bash_fn; }
        \\shopt -s dotglob
        \\
    });

    for ([_][]const u8{ "/bin/zsh", "/bin/bash" }) |sh| {
        Io.Dir.cwd().access(io, sh, .{ .execute = true }) catch continue;
        var env = std.process.Environ.Map.init(a);
        try env.put("SHELL", sh);
        try env.put("HOME", root);
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("SECRET_PROVIDER_KEY", "top-secret-value");

        var cache: Snapshot = .{};
        const res = try cache.resolve(testing.allocator, a, io, &env, .{ .hidden = &.{"SECRET_PROVIDER_KEY"} }, data_root, root);
        try testing.expect(res.snapshot_path != null);
        try testing.expect(res.login_path != null);
        const snap_path = res.snapshot_path.?;

        // Snapshot file exists, is private (0600), and does not contain hidden secrets.
        const st = try Io.Dir.cwd().statFile(io, snap_path, .{});
        try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode())) & 0o777);
        const content = util.readFile(a, io, snap_path, 1 << 20).?;
        try testing.expect(std.mem.find(u8, content, "top-secret-value") == null);
        try testing.expect(std.mem.find(u8, content, "hi_alias") != null);
        try testing.expect(std.mem.find(u8, content, "hi_fn") != null);
        try testing.expect(std.mem.find(u8, content, "chpwd") == null);
        try testing.expect(std.mem.find(u8, content, "_comp_fn") == null);
        try testing.expect(std.mem.find(u8, content, "GLOBAL_ALIAS") == null);

        // Metadata captures alias and user function, skipping completion/hook functions.
        var saw_alias = false;
        for (res.profile.aliases) |al| {
            if (std.mem.eql(u8, al.name, "hi_alias")) saw_alias = true;
            try testing.expect(!std.mem.eql(u8, al.name, "GLOBAL_ALIAS"));
        }
        try testing.expect(saw_alias);

        var saw_fn = false;
        for (res.profile.functions) |fn_name| {
            if (std.mem.eql(u8, fn_name, "hi_fn")) saw_fn = true;
            try testing.expect(!std.mem.eql(u8, fn_name, "chpwd"));
            try testing.expect(!std.mem.eql(u8, fn_name, "_comp_fn"));
        }
        try testing.expect(saw_fn);

        // Second resolve hits cache without creating a new file.
        const res2 = try cache.resolve(testing.allocator, a, io, &env, .{ .hidden = &.{"SECRET_PROVIDER_KEY"} }, data_root, root);
        try testing.expectEqualStrings(snap_path, res2.snapshot_path.?);

        // deinit deletes the snapshot file.
        cache.deinit(io);
        try testing.expect(!util.exists(io, snap_path));
    }
}

test "shell snapshot: falls back cleanly when profile hangs or fails" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data_root = try std.fs.path.join(a, &.{ root, "data" });

    // Hanging profile times out cleanly and removes temporary files.
    // Without zsh, as on many Linux systems, bash runs instead.
    for ([_][]const u8{ ".zshrc", ".bashrc" }) |rc| try tmp.dir.writeFile(io, .{ .sub_path = rc, .data = "sleep 5\n" });
    var env = std.process.Environ.Map.init(a);
    try env.put("SHELL", "/bin/zsh");
    try env.put("HOME", root);
    try env.put("PATH", "/usr/bin:/bin");

    var cache: Snapshot = .{ .timeout_ms = 200 };
    defer cache.deinit(io);
    const t0 = util.monoMs(io);
    const hung = try cache.resolve(testing.allocator, a, io, &env, .{}, data_root, root);
    try testing.expect(util.monoMs(io) - t0 < 2000);
    try testing.expect(hung.snapshot_path == null);
    try testing.expect(hung.login_path == null);
    try testing.expectEqual(@as(usize, 0), hung.profile.aliases.len);
    try testing.expectEqual(@as(usize, 0), hung.profile.functions.len);

    // Failing profile (exit 1) also falls back cleanly.
    for ([_][]const u8{ ".zshrc", ".bashrc" }) |rc| try tmp.dir.writeFile(io, .{ .sub_path = rc, .data = "exit 1\n" });
    try env.put("PATH", "/usr/bin:/bin:."); // change key to bypass cache
    const failed = try cache.resolve(testing.allocator, a, io, &env, .{}, data_root, root);
    try testing.expect(failed.snapshot_path == null);
    try testing.expect(failed.login_path == null);
}

test "shell snapshot: handles set -e/-u profiles, multiline bash aliases, and non-blocking cachedProfile" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data_root = try std.fs.path.join(a, &.{ root, "data" });

    // `set -e` and `set -u` with no functions/aliases must not abort capture.
    try tmp.dir.writeFile(io, .{ .sub_path = ".bashrc", .data = "set -e\nset -u\nexport PATH=\"/strict/bash:$PATH\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "setopt errexit nounset\nexport PATH=\"/strict/zsh:$PATH\"\n" });

    for ([_][2][]const u8{ .{ "/bin/bash", "/strict/bash" }, .{ "/bin/zsh", "/strict/zsh" } }) |pair| {
        Io.Dir.cwd().access(io, pair[0], .{ .execute = true }) catch continue;
        var env = std.process.Environ.Map.init(a);
        try env.put("SHELL", pair[0]);
        try env.put("HOME", root);
        try env.put("PATH", "/usr/bin:/bin");

        var cache: Snapshot = .{};
        defer cache.deinit(io);
        const res = try cache.resolve(testing.allocator, a, io, &env, .{}, data_root, root);
        try testing.expect(res.snapshot_path != null);
        try testing.expect(std.mem.find(u8, res.login_path orelse "", pair[1]) != null);
    }

    // Multiline bash alias keeps valid syntax in the snapshot and full body in metadata.
    if (Io.Dir.cwd().access(io, "/bin/bash", .{ .execute = true })) |_| {
        try tmp.dir.writeFile(io, .{
            .sub_path = ".bashrc",
            .data = "alias multi='echo line1\nrm -rf tmp'\nalias after='echo ok'\n",
        });
        var env = std.process.Environ.Map.init(a);
        try env.put("SHELL", "/bin/bash");
        try env.put("HOME", root);
        try env.put("PATH", "/usr/bin:/bin");

        var cache: Snapshot = .{};
        defer cache.deinit(io);
        const res = try cache.resolve(testing.allocator, a, io, &env, .{}, data_root, root);
        try testing.expect(res.snapshot_path != null);
        var saw_multi = false;
        var saw_after = false;
        for (res.profile.aliases) |al| {
            if (std.mem.eql(u8, al.name, "multi")) {
                try testing.expectEqualStrings("echo line1\nrm -rf tmp", al.value);
                saw_multi = true;
            }
            if (std.mem.eql(u8, al.name, "after")) saw_after = true;
        }
        try testing.expect(saw_multi and saw_after);

        // Non-blocking cachedProfile returns empty immediately while mutex is held.
        cache.mu.lockUncancelable(io);
        const while_locked = try cache.cachedProfile(io, a);
        cache.mu.unlock(io);
        try testing.expectEqual(@as(usize, 0), while_locked.aliases.len);

        const after_unlock = try cache.cachedProfile(io, a);
        try testing.expect(after_unlock.aliases.len >= 2);
    } else |_| {}
}

test "shell snapshot: removes stale zoder snapshots of dead processes without touching live or foreign files" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data_root = try std.fs.path.join(a, &.{ root, "data" });
    const snap_dir = try std.fs.path.join(a, &.{ data_root, "shell-snapshots" });
    try spill.createPrivateDir(io, snap_dir);

    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");

    // Get a provably dead PID by starting and reaping a short-lived process.
    var dead_ch = try child.start(a, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" }, .env = &env, .cwd = root });
    dead_ch.closeAll();
    _ = child.reap(dead_ch.pid);
    const dead_pid: i64 = @intCast(dead_ch.pid);

    // Start a live child process to simulate another running zoder process.
    var live_ch = try child.start(a, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30" }, .env = &env, .cwd = root });
    defer {
        child.killGroup(io, live_ch.pid, 0);
        live_ch.closeAll();
        _ = child.reap(live_ch.pid);
    }
    const live_pid: i64 = @intCast(live_ch.pid);
    const self_pid: i64 = @intCast(std.c.getpid());

    const id1 = ids.newUuid(io);
    const id2 = ids.newUuid(io);
    const id3 = ids.newUuid(io);
    const id4 = ids.newUuid(io);
    const id5 = ids.newUuid(io);
    const id6 = ids.newUuid(io);
    const id7 = ids.newUuid(io);

    const stale_snap = try std.fmt.allocPrint(a, "{s}/zoder-snapshot-{d}-zsh-{s}.sh", .{ snap_dir, dead_pid, &id1 });
    const stale_empty = try std.fmt.allocPrint(a, "{s}/zoder-snapshot-{d}-bash-{s}.sh", .{ snap_dir, dead_pid, &id2 });
    const stale_cap = try std.fmt.allocPrint(a, "{s}/zoder-capture-{d}-{s}.script", .{ snap_dir, dead_pid, &id3 });
    const live_other = try std.fmt.allocPrint(a, "{s}/zoder-snapshot-{d}-zsh-{s}.sh", .{ snap_dir, live_pid, &id4 });
    const live_self = try std.fmt.allocPrint(a, "{s}/zoder-snapshot-{d}-zsh-{s}.sh", .{ snap_dir, self_pid, &id5 });
    const qc_snap = try std.fmt.allocPrint(a, "{s}/snapshot-zsh-1700000000000-abc123.sh", .{snap_dir});
    const foreign_file = try std.fmt.allocPrint(a, "{s}/keep.txt", .{snap_dir});
    const wrong_header = try std.fmt.allocPrint(a, "{s}/zoder-snapshot-{d}-zsh-{s}.sh", .{ snap_dir, dead_pid, &id6 });
    const victim_file = try std.fs.path.join(a, &.{ root, "victim.txt" });
    const symlink_snap = try std.fmt.allocPrint(a, "{s}/zoder-snapshot-{d}-zsh-{s}.sh", .{ snap_dir, dead_pid, &id7 });

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = stale_snap, .data = "# zoder-snapshot\nunalias -a\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = stale_empty, .data = "" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = stale_cap, .data = "echo hi\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live_other, .data = "# zoder-snapshot\nunalias -a\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live_self, .data = "# zoder-snapshot\nunalias -a\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = qc_snap, .data = "# Snapshot file\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = foreign_file, .data = "keep\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = wrong_header, .data = "# not made by zoder\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = victim_file, .data = "# zoder-snapshot\nkeep\n" });
    try Io.Dir.cwd().symLink(io, victim_file, symlink_snap, .{});

    // Running resolve triggers stale cleanup and writes a PID-tagged zoder snapshot.
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "alias ok='echo ok'\n" });
    try env.put("SHELL", "/bin/zsh");
    try env.put("HOME", root);
    var cache: Snapshot = .{};
    defer cache.deinit(io);
    const res = try cache.resolve(testing.allocator, a, io, &env, .{}, data_root, root);
    try testing.expect(res.snapshot_path != null);
    const expected_prefix = try std.fmt.allocPrint(a, "zoder-snapshot-{d}-", .{self_pid});
    try testing.expect(std.mem.startsWith(u8, util.basename(res.snapshot_path.?), expected_prefix));

    // Dead-process zoder files were removed.
    try testing.expect(!util.exists(io, stale_snap));
    try testing.expect(!util.exists(io, stale_empty));
    try testing.expect(!util.exists(io, stale_cap));

    // Live, QC, foreign, wrong-header, and symlink/victim files were untouched.
    try testing.expect(util.exists(io, live_other));
    try testing.expect(util.exists(io, live_self));
    try testing.expect(util.exists(io, qc_snap));
    try testing.expect(util.exists(io, foreign_file));
    try testing.expect(util.exists(io, wrong_header));
    try testing.expect(util.exists(io, victim_file));
    try testing.expect(util.exists(io, symlink_snap));

    // Direct cleanupStale call with testing.allocator verifies zero memory leaks.
    cleanupStale(testing.allocator, io, data_root);
}
