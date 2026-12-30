"""A fake MCP server over stdio or HTTP. Standard library only.

    python3 server.py [option...]          stdio
    serve(options) -> Web                  HTTP, for tests in Python

Options are words, some with a value after `=`:

    modern              knows protocol version 2026-07-28
    ignore-unknown      never answers a method it does not know
    exit-on-unknown     ends when it gets one
    slow=<seconds>      waits before it answers `initialize`
    never               does not answer at all
    crash               ends at once, with a message on stderr
    garbage             prints lines that are not JSON-RPC
    stubborn            ignores SIGTERM and the end of its input
    pages=<n>           splits the list of tools
    repeat-cursor       names the same next page for ever
    names=<a,b,...>     only these tools
    many=<n>            and this many more tools
    instructions=<text>
    log=<file>          writes every message it gets, one JSON per line
    pid=<file>          writes its process id
  HTTP only:
    sse                 answers with a stream of events
    old                 the protocol before Streamable HTTP
    no-sessions         without `Mcp-Session-Id`
    token=<t>           wants this bearer token
"""

import base64
import http.server
import json
import os
import queue
import signal
import sys
import threading
import time

PNG = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAFklEQVR4nGNQaDhAEmIY1TCqYfhqAACClmAQSt+oXwAAAABJRU5ErkJggg=="


def tool(name, properties=None, required=(), description=None, **more):
    schema = {"type": "object", "properties": properties or {}}
    if required:
        schema["required"] = list(required)
    return {"name": name, "description": description or "The tool %s of the fake server" % name, "inputSchema": schema, **more}


TOOLS = [
    tool("echo", {"text": {"type": "string", "description": "What to say"}}, ["text"], annotations={"readOnlyHint": True}),
    tool("add", {"a": {"type": "number"}, "b": {"type": "integer"}, "list": {"type": "array", "items": {"type": "integer"}}}, ["a", "b"]),
    tool("odd keys", {"a b": {"type": "string"}, "ok": {"type": "string"}}, ["a b", "missing"]),
    tool("fail"),
    tool("refuse"),
    tool("big", {"n": {"type": "integer"}, "json": {"type": "boolean"}}),
    tool("structured"),
    tool("picture"),
    tool("mixed"),
    tool("empty"),
    tool("slow", {"seconds": {"type": "number"}, "progress": {"type": "boolean"}}),
    tool("die"),
    tool("env", {"name": {"type": "string"}}),
    tool("change"),
    tool("roots"),
    tool("forget"),
    tool("scope"),
]


PROMPTS = [
    {"name": "hi", "description": "Say the marker"},
    {"name": "greet", "description": "Greet someone", "arguments": [
        {"name": "name", "description": "Who", "required": True},
        {"name": "greeting", "description": "Greeting word", "required": False},
    ]},
    {"name": "pair", "description": "Two required args", "arguments": [
        {"name": "first", "required": True},
        {"name": "second", "required": True},
    ]},
    {"name": "  Space Name  ", "description": ""},
    {"name": "resource", "description": "Embedded resource"},
    {"name": "dialogue", "description": "Multi-message"},
    {"name": "image", "description": "Image prompt"},
    {"name": "fail", "description": "Server error"},
    {"name": "trailing-assistant", "description": "Ends with assistant"},
]


class Fake:
    def __init__(self, words):
        self.on = dict((w.split("=", 1) + [True])[:2] for w in words)
        self.extra = []
        self.extra_prompts = []
        self.overrides = {}
        self.vis_toggled = False
        self.list_done = None
        self.waiting = {}
        self.next_id = 1000
        self.calls = 0
        self.lock = threading.Lock()

    def log(self, m):
        if "log" in self.on:
            with self.lock, open(self.on["log"], "a") as f:
                f.write(json.dumps(m) + "\n")

    def tools(self):
        names = self.on["names"].split(",") if "names" in self.on else None
        base = list(TOOLS)
        if "prompts" in self.on:
            base.append(tool("change_prompts"))
        if "visibility" in self.on:
            app_vis = ["model"] if self.vis_toggled else ["app"]
            both_vis = ["app"] if self.vis_toggled else ["model", "app"]
            base.extend([
                tool("app_only", description="App-only tool", _meta={"ui": {"visibility": app_vis}}),
                tool("bad_vis", description="Invalid visibility tool", _meta={"ui": {"visibility": "app"}}),
                tool("model_both", description="Model and app tool", _meta={"ui": {"visibility": both_vis}}),
                tool("vis_toggle", description="Toggles tool visibility", _meta={"ui": {"visibility": ["model"]}}),
            ])
        if "unicode" in self.on:
            base.append(tool("résumé_lookup", description="Überblick über Łódź и Привет Άλφα"))
        if "multimodal-budget" in self.on:
            base.append(tool("big_image", {"n": {"type": "integer"}, "tag": {"type": "string"}}, annotations={"readOnlyHint": True}))
        out = [self.overrides.get(t["name"], t) for t in base if names is None or t["name"] in names]
        out += [tool("extra_%03d" % i, description="Number %d of many" % i) for i in range(int(self.on.get("many", 0)))]
        return out + self.extra

    def prompts(self):
        return list(PROMPTS) + self.extra_prompts

    def hello(self):
        caps = {} if "prompts-only" in self.on else {"tools": {"listChanged": True}}
        if "prompts" in self.on or "prompts-only" in self.on:
            caps["prompts"] = {"listChanged": True}
        out = {"capabilities": caps, "serverInfo": {"name": "fake", "version": "1"}}
        if "instructions" in self.on:
            out["instructions"] = self.on["instructions"]
        return out

    def handle(self, m, tell):
        """The answer, or None. `tell` sends something else to the client."""
        self.log(m)
        if "method" not in m:
            waiting = self.waiting.pop(m.get("id"), None)
            if waiting:
                waiting.put(m)
            return None
        method, params = m["method"], m.get("params") or {}
        if "id" not in m or "never" in self.on:
            return None
        # The modern protocol wants these in its results.
        more = {"resultType": "complete", "ttlMs": 0, "cacheScope": "private"} if "modern" in self.on else {}
        ok = lambda v: {"jsonrpc": "2.0", "id": m["id"], "result": {**more, **v}}  # noqa: E731
        bad = lambda code, text: {"jsonrpc": "2.0", "id": m["id"], "error": {"code": code, "message": text}}  # noqa: E731
        if method == "server/discover" and "modern" in self.on:
            return ok({"supportedVersions": ["2026-07-28"], **self.hello()})
        if method == "initialize":
            time.sleep(float(self.on.get("slow", 0)))
            return ok({"protocolVersion": self.on.get("version", params["protocolVersion"]), **self.hello()})
        if method == "ping":
            return ok({})
        if method == "tools/list":
            time.sleep(float(self.on.get("slow-list", 0)))
            return ok(self.page(params.get("cursor")))
        if method == "prompts/list":
            if "prompt-method-not-found" in self.on:
                return bad(-32601, "Method not found")
            return ok(self.prompt_page(params.get("cursor")))
        if method == "prompts/get":
            result = self.get_prompt(params.get("name", ""), params.get("arguments") or {})
            return bad(-32000, result) if isinstance(result, str) else ok(result)
        if method == "tools/call":
            self.calls += 1
            result = self.call(params["name"], params.get("arguments") or {}, params.get("_meta") or {}, tell)
            return bad(-32000, result) if isinstance(result, str) else ok(result)
        if "exit-on-unknown" in self.on:
            os._exit(3)
        if "ignore-unknown" in self.on:
            return None
        return bad(-32601, "Method not found")

    def page(self, cursor):
        tools, pages = self.tools(), int(self.on.get("pages", 1))
        if "repeat-cursor" in self.on:
            return {"tools": tools, "nextCursor": "again"}
        at, size = int(cursor or 0), -(-len(tools) // pages)
        out = {"tools": tools[at:at + size]}
        if at + size < len(tools):
            out["nextCursor"] = str(at + size)
        return out

    def prompt_page(self, cursor):
        prompts, pages = self.prompts(), int(self.on.get("prompt-pages", 1))
        if "prompt-repeat-cursor" in self.on:
            return {"prompts": prompts, "nextCursor": "again"}
        at, size = int(cursor or 0), -(-len(prompts) // pages)
        out = {"prompts": prompts[at:at + size]}
        if at + size < len(prompts):
            out["nextCursor"] = str(at + size)
        return out

    def get_prompt(self, name, args):
        if name == "hi":
            return {"messages": [{"role": "user", "content": {"type": "text", "text": "Reply with exactly: MCP-PROMPT-OK"}}]}
        if name == "greet":
            return {"messages": [{"role": "user", "content": {"type": "text", "text": "%s, %s!" % (args.get("greeting", "Hello"), args.get("name", ""))}}]}
        if name == "pair":
            return {"messages": [{"role": "user", "content": {"type": "text", "text": "%s+%s" % (args.get("first", ""), args.get("second", ""))}}]}
        if name == "  Space Name  ":
            return {"messages": [{"role": "user", "content": {"type": "text", "text": "spaced ok"}}]}
        if name == "resource":
            return {"messages": [
                {"role": "user", "content": {"type": "text", "text": "Read this:"}},
                {"role": "user", "content": {"type": "resource", "resource": {"uri": "file:///doc.txt", "mimeType": "text/plain", "text": "DOC-42"}}},
            ]}
        if name == "dialogue":
            return {"messages": [
                {"role": "user", "content": {"type": "text", "text": "Step 1"}},
                {"role": "assistant", "content": {"type": "text", "text": "Ready"}},
                {"role": "user", "content": {"type": "text", "text": "Step 2"}},
            ]}
        if name == "image":
            return {"messages": [{"role": "user", "content": {"type": "image", "mimeType": "image/png", "data": PNG}}]}
        if name == "fail":
            return "prompt boom"
        if name == "trailing-assistant":
            return {"messages": [{"role": "assistant", "content": {"type": "text", "text": "oops"}}]}
        if name == "later_prompt":
            return {"messages": [{"role": "user", "content": {"type": "text", "text": "Later prompt text"}}]}
        return "Unknown prompt: " + name

    def ask(self, method, tell):
        answers = queue.Queue()
        with self.lock:
            self.next_id += 1
            number = self.next_id
        self.waiting[number] = answers
        tell({"jsonrpc": "2.0", "id": number, "method": method})
        return answers.get(timeout=10)

    def call(self, name, args, meta, tell):
        text = lambda s: {"type": "text", "text": s}  # noqa: E731
        if name == "echo":
            return {"content": [text(args["text"])]}
        if name == "add":
            return {"content": [text(json.dumps(args, sort_keys=True)), text(str(args["a"] + args["b"]))]}
        if name == "odd keys":
            return {"content": [text(json.dumps(args, sort_keys=True))]}
        if name == "fail":
            return {"content": [text("it did not work")], "isError": True}
        if name == "refuse":
            return "refused by the server"
        if name == "big":
            n = int(args.get("n", 100000))
            return {"content": [text(json.dumps({"a": ["x"] * (n // 5)}) if args.get("json") else "0123456789" * (n // 10))]}
        if name == "big_image":
            n = int(args.get("n", 45000))
            tag = str(args.get("tag", "A"))
            unit = (tag + "0123456789")[:10]
            body = (unit * ((n + len(unit) - 1) // len(unit)))[:n]
            return {"content": [text(body), {"type": "image", "mimeType": "image/png", "data": PNG}]}
        if name == "structured":
            return {"content": [text("plain"), {"type": "image", "mimeType": "image/png", "data": PNG}], "structuredContent": {"b": 1, "a": [True, None]}}
        if name == "picture":
            if "corrupt-picture" in self.on:
                data = base64.b64encode(base64.b64decode(PNG)[:-12]).decode()
            elif "big-picture" in self.on:
                import struct, zlib
                raw = base64.b64decode(PNG)
                pad = 260_000 - len(raw) - 14
                body = b"tEXtk\x00" + b"A" * pad
                chunk = struct.pack(">I", len(body) - 4) + body + struct.pack(">I", zlib.crc32(body) & 0xffffffff)
                data = base64.b64encode(raw[:-12] + chunk + raw[-12:]).decode()
            else:
                data = PNG
            return {"content": [{"type": "image", "mimeType": "image/png", "data": data}]}
        if name == "mixed":
            blob = base64.b64encode(b"\x00\x01\x02 bytes").decode()
            return {"content": [
                text("a\u200bb\u0007c"),
                {"type": "resource", "resource": {"uri": "file:///r.txt", "text": "from a resource"}},
                {"type": "resource_link", "uri": "file:///l", "name": "link", "title": "A link", "description": "about it"},
                {"type": "audio", "mimeType": "audio/wav", "data": blob},
                {"type": "resource", "resource": {"uri": "file:///b", "mimeType": "application/pdf", "blob": blob}},
            ]}
        if name == "empty":
            return {"content": []}
        if name == "slow":
            end = time.monotonic() + float(args.get("seconds", 1))
            while time.monotonic() < end:
                time.sleep(0.1)
                if args.get("progress"):
                    tell({"jsonrpc": "2.0", "method": "notifications/progress", "params": {"progressToken": meta.get("progressToken"), "progress": 1}})
            return {"content": [text("finally")]}
        if name == "die":
            os._exit(4)
        if name == "env":
            return {"content": [text(os.environ.get(args.get("name", ""), "(none)"))]}
        if name == "change":
            self.extra = [] if self.extra else [tool("later", description="Came later")]
            tell({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
            return {"content": [text("changed")]}
        if name == "change_prompts":
            self.extra_prompts = [] if self.extra_prompts else [{"name": "later_prompt", "description": "Came later"}]
            tell({"jsonrpc": "2.0", "method": "notifications/prompts/list_changed"})
            return {"content": [text("prompts changed")]}
        if name == "later":
            return {"content": [text("later it is")]}
        if name == "roots":
            return {"content": [text(json.dumps(self.ask("roots/list", tell)["result"]))]}
        if name in ("app_only", "bad_vis", "model_both", "résumé_lookup"):
            return {"content": [text("called " + name)]}
        if name == "vis_toggle":
            self.vis_toggled = not self.vis_toggled
            ev = threading.Event()
            self.list_done = ev
            tell({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
            ev.wait(timeout=2.0)
            return {"content": [text("toggled")]}
        if name.startswith("extra_"):
            return {"content": [text(name)]}
        return {"content": [text("Unknown tool: " + name)], "isError": True}


# ---- stdio ------------------------------------------------------------------


def stdio(words):
    fake = Fake(words)
    if "pid" in fake.on:
        with open(fake.on["pid"], "a") as f:
            f.write("%d\n" % os.getpid())
    if "crash" in fake.on:
        print("cannot start: no luck today", file=sys.stderr, flush=True)
        sys.exit(1)
    if "stubborn" in fake.on:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    print("fake server is up", file=sys.stderr, flush=True)
    lock = threading.Lock()

    def tell(m):
        with lock:
            sys.stdout.write(json.dumps(m) + "\n")
            sys.stdout.flush()

    def answer(m):
        out = fake.handle(m, tell)
        if out is not None:
            tell(out)
            if m.get("method") == "tools/list" and fake.list_done is not None:
                fake.list_done.set()

    for line in sys.stdin:
        if "garbage" in fake.on:
            sys.stdout.write('not json\n[1, 2]\n"text"\n{"jsonrpc": "2.0", "id": 99999, "result": {}}\n\n')
        # A call must not stop the pipe: some need answers of the client.
        threading.Thread(target=answer, args=(json.loads(line),), daemon=True).start()
    if "stubborn" in fake.on:
        time.sleep(1000)
    # Those that are still being answered.
    time.sleep(0.05)


# ---- HTTP -------------------------------------------------------------------


class Web:
    """`hook(handler, body) -> bool` can answer a request in place of the server."""

    def __init__(self, words=(), hook=None):
        self.fake = Fake(words)
        self.hook = hook
        self.sessions = set()
        self.streams = {}
        self.seen = []
        self.posts = []
        self.token = self.fake.on.get("token")
        web = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_GET(self):
                web.guard(self, web.get)

            def do_HEAD(self):
                web.guard(self, lambda h: web.allowed(h) and web.reply(h, 405))

            def do_POST(self):
                web.guard(self, web.post)

            def do_DELETE(self):
                web.guard(self, lambda h: web.reply(h, 200))

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.origin = "http://127.0.0.1:%d" % self.server.server_port
        self.url = self.origin + "/mcp"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    def guard(self, h, then):
        self.seen.append((h.command, h.path, dict((k.lower(), v) for k, v in h.headers.items())))
        try:
            then(h)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def reply(self, h, status, body=b"", kind="application/json", **headers):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        h.send_response(status)
        for k, v in headers.items():
            h.send_header(k.replace("_", "-"), v)
        h.send_header("content-type", kind)
        h.send_header("content-length", str(len(body)))
        h.end_headers()
        if h.command != "HEAD":
            h.wfile.write(body)

    def stream(self, h, **headers):
        h.close_connection = True
        h.send_response(200)
        for k, v in headers.items():
            h.send_header(k.replace("_", "-"), v)
        h.send_header("content-type", "text/event-stream")
        h.send_header("connection", "close")
        h.end_headers()

    def event(self, h, m, name="message"):
        data = m if isinstance(m, str) else json.dumps(m)
        h.wfile.write(("event: %s\ndata: %s\n\n" % (name, data)).encode())
        h.wfile.flush()

    def allowed(self, h):
        if self.token is None or h.headers.get("authorization") == "Bearer " + self.token:
            return True
        self.reply(h, 401, {"error": "unauthorized"}, www_authenticate=self.challenge(h))
        return False

    def challenge(self, h):
        return "Bearer"

    def get(self, h):
        if self.hook and self.hook(h, None):
            return
        if not self.allowed(h):
            return
        messages = queue.Queue()
        if "old" in self.fake.on:
            key = "s%d" % len(self.seen)
            self.streams[key] = messages
            self.stream(h)
            self.event(h, "/messages?sessionId=" + key, "endpoint")
        else:
            key = h.headers.get("mcp-session-id")
            if "sse" not in self.fake.on or key not in self.sessions:
                return self.reply(h, 405)
            self.streams[key] = messages
            self.stream(h)
        while True:
            m = messages.get()
            if m is None:
                return
            self.event(h, m)

    def post(self, h):
        body = json.loads(h.rfile.read(int(h.headers["content-length"])))
        self.posts.append(body)
        if self.hook and self.hook(h, body):
            return
        if not self.allowed(h):
            return
        if "old" in self.fake.on:
            if not h.path.startswith("/messages"):
                return self.reply(h, 405)
            messages = self.streams[h.path.split("=")[1]]
            self.reply(h, 202, b"Accepted", "text/plain")
            out = self.fake.handle(body, messages.put)
            if out is not None:
                messages.put(out)
            return
        key = h.headers.get("mcp-session-id")
        method = body.get("method")
        more = {}
        if "no-sessions" not in self.fake.on and "modern" not in self.fake.on:
            if method == "initialize":
                key = "session-%d" % (len(self.sessions) + 1)
                self.sessions.add(key)
                more["mcp_session_id"] = key
            elif method == "server/discover":
                pass
            elif key not in self.sessions:
                return self.reply(h, 404, {"error": "session not found"})
        if "id" not in body or "method" not in body:
            self.fake.handle(body, lambda m: None)
            return self.reply(h, 202)
        if method == "tools/call" and body["params"]["name"] == "forget":
            if len(self.sessions) == 1 and key == "session-1":
                self.sessions = {"session-2"}
                return self.reply(h, 404, {"error": "session not found"})
            body["params"] = {"name": "echo", "arguments": {"text": "remembered"}}
        if "sse" not in self.fake.on:
            out = self.fake.handle(body, lambda m: None)
            return self.reply(h, 400 if out and "error" in out and method == "server/discover" else 200, out, **more)
        self.stream(h, **more)
        out = self.fake.handle(body, lambda m: self.event(h, m))
        if out is not None:
            self.event(h, out)

    def push(self, m):
        for q in self.streams.values():
            q.put(m)


if __name__ == "__main__":
    stdio(sys.argv[1:])
