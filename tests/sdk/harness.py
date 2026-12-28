"""Runs zoder against a local fake model and talks to it over its pipes.

Standard library only. Every session has its own directories and its own
process group, which is killed at the end whatever happened.
"""

import http.server
import json
import os
import queue
import shlex
import shutil
import signal
import subprocess
import tempfile
import threading
import time

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), "../.."))
BINARY = os.environ.get("ZIG_SDK_BIN", os.path.join(ROOT, "zig-out/bin/zoder"))
WAIT = 15.0


# ---- fake model -------------------------------------------------------------


def text(value, **more):
    return {"text": value, **more}


def tools(*calls, **more):
    """Each call is (name, input)."""
    return {"tools": calls, **more}


class FakeModel:
    """An OpenAI-compatible server. The first path segment picks the script;
    a script is a list of replies, or a function from the request to a reply."""

    def __init__(self):
        self.scripts = {}
        self.requests = {}
        self.lock = threading.Lock()
        model = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["content-length"])))
                key = self.path.split("/")[1]
                try:
                    model.answer(self, key, body)
                except (BrokenPipeError, ConnectionResetError):
                    pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.port = self.server.server_port
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def register(self, key, script):
        self.scripts[key] = script
        self.requests[key] = []

    def answer(self, handler, key, body):
        with self.lock:
            seen = self.requests.setdefault(key, [])
            seen.append({"body": body, "auth": handler.headers.get("authorization", "")})
            number = len(seen)
        script = self.scripts.get(key, [])
        reply = script(body, number) if callable(script) else script[min(number, len(script)) - 1]
        handler.close_connection = True
        if reply.get("delay"):
            time.sleep(reply["delay"])
        if reply.get("status"):
            data = json.dumps({"error": {"message": reply.get("message", "model failed")}}).encode()
            handler.send_response(reply["status"])
            handler.send_header("content-type", "application/json")
            handler.send_header("content-length", str(len(data)))
            handler.end_headers()
            handler.wfile.write(data)
            return
        handler.send_response(200)
        handler.send_header("content-type", "text/event-stream")
        handler.send_header("connection", "close")
        handler.end_headers()

        def chunk(delta, finish=None):
            data = {"id": "chatcmpl-%d" % number, "object": "chat.completion.chunk", "model": body.get("model", "m"),
                    "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
            handler.wfile.write(("data: %s\n\n" % json.dumps(data)).encode())
            handler.wfile.flush()

        for part in reply.get("parts", ()):  # one after the other
            chunk({"role": "assistant", "content": part})
            time.sleep(reply.get("pause", 0))
        if reply.get("thinking"):
            chunk({"role": "assistant", "reasoning_content": reply["thinking"]})
        if reply.get("text"):
            chunk({"role": "assistant", "content": reply["text"]})
        for at, (name, value) in enumerate(reply.get("tools", ())):
            call = {"index": at, "id": "call_%d_%d" % (number, at), "type": "function", "function": {"name": name, "arguments": json.dumps(value)}}
            chunk({"role": "assistant", "tool_calls": [call]})
        if reply.get("hang"):
            time.sleep(reply["hang"])
            return
        chunk({}, reply.get("finish_reason") or ("tool_calls" if reply.get("tools") else "stop"))
        handler.wfile.write(b"data: [DONE]\n\n")


# ---- sessions ---------------------------------------------------------------


class Failure(AssertionError):
    pass


def check(condition, message):
    if not condition:
        raise Failure(message)


def equal(got, want, what="value"):
    if got != want:
        raise Failure("%s\n     got: %s\n    want: %s" % (what, json.dumps(got)[:1500], json.dumps(want)[:1500]))


def _matches_marker(cmd, marker):
    """True when `marker` appears in `cmd` as a full path or directory prefix."""
    start = 0
    step = len(marker)
    while True:
        idx = cmd.find(marker, start)
        if idx < 0:
            return False
        end = idx + step
        if end == len(cmd) or cmd[end] in "/ \t'\":;)":
            return True
        start = idx + 1


def kill_process_groups(marker):
    """Kills leftover process groups whose command line contains `marker`,
    skipping this process and its own process group."""
    if not marker:
        return
    marker = marker.rstrip("/") or marker
    my_pid = os.getpid()
    my_pgrp = os.getpgrp()
    try:
        out = subprocess.run(
            ["ps", "-axww", "-o", "pid=,pgid=,command="],
            capture_output=True, encoding="utf-8", errors="replace", check=False,
        ).stdout
    except OSError:
        return
    pgids = set()
    for line in out.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 3:
            continue
        try:
            pid, pgid = int(parts[0]), int(parts[1])
        except ValueError:
            continue
        if not _matches_marker(parts[2], marker) or pid == my_pid or pgid <= 1 or pgid == my_pgrp:
            continue
        pgids.add(pgid)
    for pgid in pgids:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
    deadline = time.monotonic() + 1.0
    while pgids and time.monotonic() < deadline:
        for pgid in list(pgids):
            try:
                os.killpg(pgid, 0)
            except (ProcessLookupError, PermissionError):
                pgids.discard(pgid)
        if pgids:
            time.sleep(0.01)


def wait_until(path, step=0.1, limit=60):
    """Bounded shell loop waiting for `path` to exist, exiting 1 on timeout."""
    count = max(1, round(limit / step))
    return 'i=""; until [ -e %s ]; do [ "${#i}" -ge %d ] && exit 1; sleep %s; i="${i}x"; done' % (shlex.quote(path), count, step)


def wait_loop(step=0.1, limit=60):
    """Bounded shell idle loop, exiting after ~`limit` s."""
    count = max(1, round(limit / step))
    return 'i=""; while [ "${#i}" -lt %d ]; do sleep %s; i="${i}x"; done' % (count, step)


class Session:
    counter = 0
    counter_lock = threading.Lock()

    def __init__(self, model, script=(), args=(), env=None, sdk=True, settings=None, model_flag=True, text_prompt=None, reader=True, files=None, config=None):
        """`config`: a configuration directory to share; it holds sessions and credentials too."""
        with Session.counter_lock:
            Session.counter += 1
            self.key = "s%d" % Session.counter
        self.model = model
        model.register(self.key, script)
        self.base = os.path.realpath(tempfile.mkdtemp(prefix="qz-control-"))
        self.cwd = os.path.join(self.base, "ws")
        for name in ("ws", "home", "config"):
            os.mkdir(os.path.join(self.base, name))
        provider = {"baseUrl": "http://127.0.0.1:%d/%s/v1" % (model.port, self.key), "apiKey": "test-key-1", "models": [{"model": "m1"}, {"model": "m2"}]}
        with open(os.path.join(self.base, "config/settings.json"), "w") as f:
            json.dump({"providers": {"p": provider}, **(settings or {})}, f)
        for name, body in (files or {}).items():
            path = os.path.join(self.cwd, name)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write(body)
        full = {"PATH": os.environ["PATH"], "HOME": os.path.join(self.base, "home"), "SHELL": "/bin/sh", "TMPDIR": self.base,
                "QODER_CONFIG_DIR": config or os.path.join(self.base, "config"), "ZODER_TEST_TOOLS": "1", "GIT_CONFIG_NOSYSTEM": "1"}
        if sdk:
            full["QODER_AGENT_SDK_ENTRYPOINT"] = "sdk-py"
        full.update(env or {})
        command = [BINARY, "--print", "--output-format", "stream-json"]
        command += [text_prompt] if text_prompt is not None else ["--input-format", "stream-json"]
        if model_flag:
            command += ["--model", "p/m1"]
        if config:
            command += ["--settings", os.path.join(self.base, "config/settings.json")]
        self.stderr_path = os.path.join(self.base, "stderr")
        with open(self.stderr_path, "wb") as err:
            self.process = subprocess.Popen(command + list(args), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err,
                                            cwd=self.cwd, env=full, start_new_session=True)
        self.frames = []
        self.incoming = queue.Queue()
        self.bad_lines = []
        self.reader = threading.Thread(target=self.read, daemon=True)
        if reader:
            self.reader.start()
        self.next_id = 0

    def __enter__(self):
        return self

    def __exit__(self, kind, value, trace):
        try:
            try:
                os.killpg(self.process.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            self.process.wait()
            kill_process_groups(self.base)
            if isinstance(value, Exception):
                tail = "\n".join(json.dumps(f)[:300] for f in self.frames[-12:])
                value.args = ("%s\n  last frames:\n%s\n  stderr: %s" % (value, tail, self.stderr()[-800:]),)
        finally:
            shutil.rmtree(self.base, ignore_errors=True)

    def read(self):
        for raw in self.process.stdout:
            try:
                frame = json.loads(raw)
            except ValueError:
                self.bad_lines.append(raw)
                continue
            self.frames.append(frame)
            self.incoming.put(frame)
        self.incoming.put(None)

    def stderr(self):
        with open(self.stderr_path, encoding="utf-8", errors="replace") as f:
            return f.read()

    def path(self, name):
        return os.path.join(self.cwd, name)

    def requests(self):
        return self.model.requests[self.key]

    def asked(self, count):
        """Waits until the model has received this many requests."""
        deadline = time.monotonic() + WAIT
        while len(self.requests()) < count:
            check(time.monotonic() < deadline, "the model was not asked")
            time.sleep(0.01)

    # ---- sending ----

    def raw(self, data):
        self.process.stdin.write(data if isinstance(data, bytes) else data.encode())
        self.process.stdin.flush()

    def send(self, value):
        self.raw(json.dumps(value) + "\n")

    def user(self, content, **more):
        self.send({"type": "user", "session_id": "default", "message": {"role": "user", "content": content}, "parent_tool_use_id": None, **more})

    def ask(self, subtype, **fields):
        """Sends a control request and returns its id."""
        self.next_id += 1
        request_id = "req_%d" % self.next_id
        self.send({"type": "control_request", "request_id": request_id, "request": {"subtype": subtype, **fields}})
        return request_id

    def reply(self, request, data=None):
        self.send({"type": "control_response", "response": {"subtype": "success", "request_id": request["request_id"], "response": data or {}}})

    def refuse(self, request, message, **more):
        self.send({"type": "control_response", "response": {"subtype": "error", "request_id": request["request_id"], "error": message, **more}})

    def end(self):
        self.process.stdin.close()

    # ---- receiving ----

    def until(self, wanted, what, timeout=WAIT):
        """The next frame that `wanted` accepts; others are skipped."""
        deadline = time.monotonic() + timeout
        while True:
            try:
                frame = self.incoming.get(timeout=max(0.01, deadline - time.monotonic()))
            except queue.Empty:
                raise Failure("no %s within %.1f s" % (what, timeout)) from None
            if frame is None:
                self.incoming.put(None)
                raise Failure("the output ended before %s" % what)
            if wanted(frame):
                return frame

    def quiet(self, wanted, what, seconds=0.4):
        """Fails when a frame that `wanted` accepts arrives soon."""
        try:
            self.until(wanted, what, seconds)
        except Failure:
            return
        raise Failure("unexpected %s" % what)

    def response(self, request_id, timeout=WAIT):
        frame = self.until(lambda f: f["type"] == "control_response" and f["response"]["request_id"] == request_id, "reply to " + request_id, timeout)
        return frame["response"]

    def call(self, subtype, **fields):
        return self.response(self.ask(subtype, **fields))

    def ok(self, subtype, **fields):
        r = self.call(subtype, **fields)
        equal(r["subtype"], "success", "%s: %s" % (subtype, r.get("error")))
        return r.get("response")

    def error(self, subtype, **fields):
        r = self.call(subtype, **fields)
        equal(r["subtype"], "error", subtype)
        return r["error"]

    def incoming_request(self, subtype, timeout=WAIT):
        return self.until(lambda f: f["type"] == "control_request" and f["request"]["subtype"] == subtype, subtype, timeout)

    def cancel_of(self, request, timeout=WAIT):
        return self.until(lambda f: f["type"] == "control_cancel_request" and f["request_id"] == request["request_id"], "cancel of a request", timeout)

    def result(self, timeout=WAIT):
        return self.until(lambda f: f["type"] == "result", "result", timeout)

    def tool_result(self, timeout=WAIT):
        def wanted(f):
            return f["type"] == "user" and isinstance(f["message"]["content"], list) and f["message"]["content"][0]["type"] == "tool_result"
        return self.until(wanted, "tool result", timeout)["message"]["content"][0]

    def init(self, **fields):
        return self.ok("initialize", **fields)

    def exit(self, code, timeout=WAIT):
        try:
            got = self.process.wait(timeout)
        except subprocess.TimeoutExpired:
            raise Failure("still running after %.1f s" % timeout) from None
        self.reader.join(WAIT)
        equal(self.bad_lines, [], "lines that are not JSON")
        equal(got, code, "exit code")


def lifecycle(session, uuid):
    return [f["state"] for f in session.frames if f["type"] == "command_lifecycle" and f["command_uuid"] == uuid]


def uid(n):
    return "00000000-0000-4000-8000-%012d" % n
