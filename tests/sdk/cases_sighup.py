"""SIGHUP cleanup: formats, foreground/background commands, PTY close, EPIPE,
second signal, nohup, and child signal dispositions."""

import fcntl
import json
import os
import re
import select
import shutil
import signal
import subprocess
import tempfile
import termios
import time
import uuid

from harness import BINARY, Session, check, equal, text, tools


def _setup_run(model, script, settings=None, env=None):
    key = "hup-%s" % uuid.uuid4().hex[:8]
    model.register(key, script)
    base = os.path.realpath(tempfile.mkdtemp(prefix="qz-sighup-"))
    ws = os.path.join(base, "ws")
    for name in ("ws", "home", "config", "state"):
        os.mkdir(os.path.join(base, name))
    provider = {
        "baseUrl": "http://127.0.0.1:%d/%s/v1" % (model.port, key),
        "apiKey": "test-key-1",
        "models": [{"model": "m1"}],
    }
    with open(os.path.join(base, "config/settings.json"), "w") as f:
        json.dump({"providers": {"p": provider}, **(settings or {})}, f)
    full_env = {
        "PATH": os.environ["PATH"],
        "HOME": os.path.join(base, "home"),
        "SHELL": "/bin/sh",
        "TMPDIR": base,
        "QODER_CONFIG_DIR": os.path.join(base, "config"),
        "QODERCLI_ZIG_HOME": os.path.join(base, "state"),
        "GIT_CONFIG_NOSYSTEM": "1",
    }
    full_env.update(env or {})
    return key, base, ws, full_env


def _transcript_path(base, ws, session_id):
    slug = re.sub(r"[^A-Za-z0-9]", "-", ws)
    return os.path.join(base, "state", "projects", slug, "%s.jsonl" % session_id)


def _wait_for_requests(model, key, count=1, timeout=10.0):
    deadline = time.monotonic() + timeout
    while len(model.requests.get(key, ())) < count and time.monotonic() < deadline:
        time.sleep(0.02)
    check(len(model.requests.get(key, ())) >= count, "expected %d model requests" % count)


def _wait_for_file(path, timeout=10.0):
    deadline = time.monotonic() + timeout
    while not os.path.exists(path) and time.monotonic() < deadline:
        time.sleep(0.02)
    check(os.path.exists(path), "missing marker file: " + path)


def _wait_for_pid(path, timeout=10.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if os.path.exists(path):
            text_val = open(path).read().strip()
            if text_val.isdigit():
                return int(text_val)
        time.sleep(0.02)
    raise AssertionError("missing pid in file: " + path)


def _pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def _reap(p):
    if p is None:
        return
    if p.poll() is None:
        p.kill()
        p.wait(5)
    for stream in (p.stdin, p.stdout, p.stderr):
        if stream is not None and not stream.closed:
            stream.close()


def _kill_pid_file(path):
    if not os.path.exists(path):
        return
    try:
        pid = int(open(path).read().strip())
        os.kill(pid, signal.SIGKILL)
    except Exception:
        pass


def _session_end_hook(marker_path, extra=""):
    cmd = "%scat > %s" % (extra, marker_path)
    return {"hooks": {"SessionEnd": [{"hooks": [{"type": "command", "command": cmd}]}]}}


def test_formats_with_pipes(model):
    """text, json, and stream-json all exit 129 on SIGHUP, emit result, run SessionEnd, and flush transcript."""
    for fmt in ("text", "json", "stream-json"):
        sid = str(uuid.uuid4())
        key, base, ws, env = _setup_run(model, [text("partial", hang=10)])
        marker = os.path.join(base, "session-end.json")
        p = None
        try:
            with open(os.path.join(base, "config/settings.json")) as f:
                cfg = json.load(f)
            cfg.update(_session_end_hook(marker))
            with open(os.path.join(base, "config/settings.json"), "w") as f:
                json.dump(cfg, f)
            p = subprocess.Popen(
                [BINARY, "-p", "hi", "-m", "p/m1", "-o", fmt, "--session-id", sid],
                cwd=ws, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            _wait_for_requests(model, key, 1)
            time.sleep(0.2)
            started = time.monotonic()
            p.send_signal(signal.SIGHUP)
            out, err = p.communicate(timeout=8)
            equal(p.returncode, 129, "%s: stderr=%s" % (fmt, err))
            check(time.monotonic() - started < 5, "%s: cleanup took too long" % fmt)
            if fmt == "text":
                equal(out.strip(), "Operation aborted", fmt)
            elif fmt == "json":
                frame = json.loads(out.strip())
                equal((frame["type"], frame["is_error"]), ("result", True), fmt)
            else:
                lines = [json.loads(line) for line in out.splitlines() if line.strip()]
                check(lines and lines[-1]["type"] == "result" and lines[-1]["is_error"], "%s: %s" % (fmt, out))
            check(os.path.exists(marker), "%s: SessionEnd hook did not run" % fmt)
            hook_in = json.loads(open(marker).read())
            equal((hook_in["hook_event_name"], hook_in["reason"]), ("SessionEnd", "other"), fmt)
            tpath = _transcript_path(base, ws, sid)
            check(os.path.exists(tpath) and os.path.getsize(tpath) > 0, "%s: transcript missing" % fmt)
            transcript_text = open(tpath).read()
            check('"hi"' in transcript_text, "%s: prompt missing from transcript" % fmt)
            for line in transcript_text.splitlines():
                if line.strip():
                    json.loads(line)
        finally:
            _reap(p)
            shutil.rmtree(base, ignore_errors=True)


def test_foreground_and_background_commands(model):
    """Both foreground and background commands are killed cleanly on SIGHUP."""
    sid = str(uuid.uuid4())
    key, base, ws, env = _setup_run(model, [])
    fg_pid_file = os.path.join(base, "fg.pid")
    bg_pid_file = os.path.join(base, "bg.pid")
    hook_file = os.path.join(base, "ended.json")
    p = None
    try:
        model.register(
            key,
            [
                tools(("Bash", {"command": "sleep 30 & echo $! > %s; wait" % bg_pid_file, "run_in_background": True})),
                tools(("Bash", {"command": "sleep 30 & echo $! > %s; wait" % fg_pid_file})),
                text("done"),
            ],
        )
        with open(os.path.join(base, "config/settings.json")) as f:
            cfg = json.load(f)
        cfg.update(_session_end_hook(hook_file))
        with open(os.path.join(base, "config/settings.json"), "w") as f:
            json.dump(cfg, f)
        p = subprocess.Popen(
            [BINARY, "-p", "go", "-m", "p/m1", "--yolo", "-o", "stream-json", "--session-id", sid],
            cwd=ws, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        bg_pid = _wait_for_pid(bg_pid_file)
        fg_pid = _wait_for_pid(fg_pid_file)
        started = time.monotonic()
        p.send_signal(signal.SIGHUP)
        out, err = p.communicate(timeout=10)
        equal(p.returncode, 129, err)
        check(time.monotonic() - started < 6, "took too long")
        time.sleep(0.1)
        check(not _pid_alive(fg_pid), "foreground child %d still alive" % fg_pid)
        check(not _pid_alive(bg_pid), "background child %d still alive" % bg_pid)
        check(os.path.exists(hook_file), "SessionEnd did not run")
        lines = [json.loads(line) for line in out.splitlines() if line.strip()]
        results = [f for f in lines if f["type"] == "result"]
        check(len(results) == 1 and results[0]["is_error"], out)
        check(os.path.exists(_transcript_path(base, ws, sid)), "transcript missing")
    finally:
        _reap(p)
        for pf in (fg_pid_file, bg_pid_file):
            _kill_pid_file(pf)
        shutil.rmtree(base, ignore_errors=True)


def test_closed_pty(model):
    """Closing the controlling PTY delivers SIGHUP + EIO; cleanup finishes cleanly with exit 129."""
    for fmt in ("text", "json", "stream-json"):
        sid = str(uuid.uuid4())
        key, base, ws, env = _setup_run(model, [])
        fg_pid_file = os.path.join(base, "fg.pid")
        bg_pid_file = os.path.join(base, "bg.pid")
        hook_file = os.path.join(base, "ended.json")
        master, slave = os.openpty()
        p = None
        try:
            model.register(
                key,
                [
                    tools(("Bash", {"command": "sleep 30 & echo $! > %s; wait" % bg_pid_file, "run_in_background": True})),
                    tools(("Bash", {"command": "sleep 30 & echo $! > %s; wait" % fg_pid_file})),
                    text("done"),
                ],
            )
            with open(os.path.join(base, "config/settings.json")) as f:
                cfg = json.load(f)
            cfg.update(_session_end_hook(hook_file))
            with open(os.path.join(base, "config/settings.json"), "w") as f:
                json.dump(cfg, f)

            def attach():
                os.setsid()
                fcntl.ioctl(slave, termios.TIOCSCTTY, 0)

            p = subprocess.Popen(
                [BINARY, "-p", "go", "-m", "p/m1", "--yolo", "-o", fmt, "--session-id", sid],
                cwd=ws, env=env, stdin=slave, stdout=slave, stderr=slave, preexec_fn=attach,
            )
            os.close(slave)
            slave = -1
            # Drain master while waiting so PTY output buffer never fills.
            def _ready(path):
                return os.path.exists(path) and open(path).read().strip().isdigit()

            deadline = time.monotonic() + 10
            while not (_ready(bg_pid_file) and _ready(fg_pid_file)) and time.monotonic() < deadline:
                if select.select([master], [], [], 0.05)[0]:
                    try:
                        os.read(master, 4096)
                    except OSError:
                        break
            bg_pid = _wait_for_pid(bg_pid_file, timeout=1.0)
            fg_pid = _wait_for_pid(fg_pid_file, timeout=1.0)
            started = time.monotonic()
            os.close(master)
            master = -1
            equal(p.wait(10), 129, "%s: wrong exit code on closed PTY" % fmt)
            check(time.monotonic() - started < 6, "%s: cleanup exceeded bound" % fmt)
            time.sleep(0.1)
            check(not _pid_alive(fg_pid), "%s: foreground child still alive" % fmt)
            check(not _pid_alive(bg_pid), "%s: background child still alive" % fmt)
            check(os.path.exists(hook_file), "%s: SessionEnd did not run on closed PTY" % fmt)
            check(os.path.exists(_transcript_path(base, ws, sid)), "%s: transcript missing" % fmt)
        finally:
            if slave >= 0:
                os.close(slave)
            if master >= 0:
                os.close(master)
            _reap(p)
            for pf in (fg_pid_file, bg_pid_file):
                _kill_pid_file(pf)
            shutil.rmtree(base, ignore_errors=True)


def test_broken_pipe_with_sighup(model):
    """When stdout pipe is already closed (EPIPE), SIGHUP still runs cleanup and exits 129."""
    sid = str(uuid.uuid4())
    key, base, ws, env = _setup_run(model, [text("partial", hang=10)])
    hook_file = os.path.join(base, "ended.json")
    p = None
    try:
        with open(os.path.join(base, "config/settings.json")) as f:
            cfg = json.load(f)
        cfg.update(_session_end_hook(hook_file))
        with open(os.path.join(base, "config/settings.json"), "w") as f:
            json.dump(cfg, f)
        p = subprocess.Popen(
            [BINARY, "-p", "hi", "-m", "p/m1", "-o", "stream-json", "--session-id", sid],
            cwd=ws, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        # Read init frame, then close stdout reader so subsequent writes hit EPIPE.
        init_line = p.stdout.readline()
        check(init_line, "missing init frame")
        _wait_for_requests(model, key, 1)
        p.stdout.close()
        p.send_signal(signal.SIGHUP)
        equal(p.wait(8), 129)
        check(os.path.exists(hook_file), "SessionEnd did not run with EPIPE")
        check(os.path.exists(_transcript_path(base, ws, sid)), "transcript missing")
    finally:
        _reap(p)
        shutil.rmtree(base, ignore_errors=True)


def test_second_signal_exits_immediately(model):
    """A second SIGHUP or SIGTERM during cleanup ends the process immediately."""
    for second_sig, want_code in ((signal.SIGHUP, 129), (signal.SIGTERM, 143)):
        key, base, ws, env = _setup_run(model, [text("partial", hang=10)])
        hook_pid_file = os.path.join(base, "hook.pid")
        p = None
        try:
            with open(os.path.join(base, "config/settings.json")) as f:
                cfg = json.load(f)
            cfg["hooks"] = {
                "SessionEnd": [{"hooks": [{"type": "command", "command": "sleep 10 & echo $! > %s; wait" % hook_pid_file, "timeout": 15}]}],
            }
            with open(os.path.join(base, "config/settings.json"), "w") as f:
                json.dump(cfg, f)
            p = subprocess.Popen(
                [BINARY, "-p", "hi", "-m", "p/m1", "-o", "stream-json"],
                cwd=ws, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
            _wait_for_requests(model, key, 1)
            time.sleep(0.15)
            p.send_signal(signal.SIGHUP)
            _wait_for_pid(hook_pid_file, timeout=6.0)
            t0 = time.monotonic()
            p.send_signal(second_sig)
            equal(p.wait(5), want_code)
            check(time.monotonic() - t0 < 2.0, "second signal did not exit immediately")
        finally:
            _reap(p)
            _kill_pid_file(hook_pid_file)
            shutil.rmtree(base, ignore_errors=True)


def test_nohup_ignores_sighup(model):
    """A process started with SIGHUP ignored (like nohup) keeps ignoring it."""
    key, base, ws, env = _setup_run(model, [text("survived", delay=0.8)])
    p = None
    try:
        def ignore_hup():
            signal.signal(signal.SIGHUP, signal.SIG_IGN)

        p = subprocess.Popen(
            [BINARY, "-p", "hi", "-m", "p/m1", "-o", "text"],
            cwd=ws, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            preexec_fn=ignore_hup,
        )
        _wait_for_requests(model, key, 1)
        p.send_signal(signal.SIGHUP)
        out, err = p.communicate(timeout=10)
        equal(p.returncode, 0, err)
        equal(out.strip(), "survived")
    finally:
        _reap(p)
        shutil.rmtree(base, ignore_errors=True)


def test_children_keep_default_sighup(model):
    """Bash tool and hook children observe default, unblocked SIGHUP disposition."""
    key, base, ws, env = _setup_run(model, [])
    hook_disp = os.path.join(base, "hook-disp.txt")
    bash_disp = os.path.join(base, "bash-disp.txt")
    check_py = (
        "python3 -c 'import signal; "
        "dfl = signal.getsignal(signal.SIGHUP) == signal.SIG_DFL; "
        "unblocked = signal.SIGHUP not in signal.pthread_sigmask(signal.SIG_BLOCK, set()); "
        "print(int(dfl and unblocked))'"
    )
    p = None
    try:
        model.register(key, [tools(("Bash", {"command": "%s > %s" % (check_py, bash_disp)})), text("done")])
        with open(os.path.join(base, "config/settings.json")) as f:
            cfg = json.load(f)
        cfg["hooks"] = {"SessionStart": [{"hooks": [{"type": "command", "command": "%s > %s" % (check_py, hook_disp)}]}]}
        with open(os.path.join(base, "config/settings.json"), "w") as f:
            json.dump(cfg, f)
        p = subprocess.Popen(
            [BINARY, "-p", "go", "-m", "p/m1", "--yolo", "-o", "text"],
            cwd=ws, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        out, err = p.communicate(timeout=15)
        equal(p.returncode, 0, err)
        equal(open(bash_disp).read().strip(), "1", "Bash child did not inherit default unblocked SIGHUP")
        equal(open(hook_disp).read().strip(), "1", "Hook child did not inherit default unblocked SIGHUP")
    finally:
        _reap(p)
        shutil.rmtree(base, ignore_errors=True)


def test_sdk_session_sighup_with_background_and_hook(model):
    """SDK session stops background commands, runs SessionEnd, and exits 129 on SIGHUP."""
    with tempfile.TemporaryDirectory() as d:
        bg_pid_file = os.path.join(d, "bg.pid")
        hook_file = os.path.join(d, "ended.json")
        script = [
            tools(("Bash", {"command": "sleep 30 & echo $! > %s; wait" % bg_pid_file, "run_in_background": True})),
            text("waiting", hang=10),
        ]
        try:
            with Session(model, script, args=["--yolo"], settings=_session_end_hook(hook_file)) as s:
                s.init()
                s.user("go")
                bg_pid = _wait_for_pid(bg_pid_file)
                started = time.monotonic()
                os.kill(s.process.pid, signal.SIGHUP)
                s.exit(129, 6)
                check(time.monotonic() - started < 6, "SDK SIGHUP cleanup took too long")
                time.sleep(0.1)
                check(not _pid_alive(bg_pid), "SDK background child still alive")
                check(os.path.exists(hook_file), "SDK SessionEnd hook did not run")
        finally:
            if os.path.exists(bg_pid_file):
                try:
                    os.kill(int(open(bg_pid_file).read().strip()), signal.SIGKILL)
                except Exception:
                    pass
