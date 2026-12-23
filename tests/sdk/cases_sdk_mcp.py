"""MCP servers inside the host."""

import json
import threading

from harness import Session, check, equal, text, tools

PING = {"name": "ping", "description": "Answers pong", "inputSchema": {"type": "object", "properties": {"n": {"type": "integer"}}, "required": ["n"]},
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True}}


class Host:
    """Answers `mcp_message` from a table of servers, on its own thread."""

    def __init__(self, session, servers, call=None, prompts=None):
        self.session, self.servers, self.seen = session, servers, []
        self.prompts = prompts or {}
        self.call = call or (lambda server, params: {"content": [{"type": "text", "text": "pong %s" % params["arguments"]["n"]}]})
        until = session.until

        def answering(wanted, what, timeout=15.0):
            """Everything that reads frames also serves the requests."""
            while True:
                f = until(lambda f: self.is_mine(f) or wanted(f), what, timeout)
                if not self.is_mine(f):
                    return f
                threading.Thread(target=self.serve, args=(f,)).start()
                if wanted(f):
                    return f

        session.until = answering

    def is_mine(self, f):
        return f["type"] == "control_request" and f["request"]["subtype"] == "mcp_message"

    def serve(self, f):
        server, m = f["request"]["server_name"], f["request"]["message"]
        self.seen.append((server, m["method"]))
        given = self.servers[server]
        if given == "silent":
            return
        if given == "error":
            return self.session.refuse(f, "no such server")
        if given == "malformed":
            return self.session.reply(f, {"nope": 1})
        if "id" not in m:
            return self.session.reply(f, {"mcp_response": {"jsonrpc": "2.0"}})
        if m["method"] == "initialize":
            caps = {"tools": {}}
            if server in self.prompts:
                caps["prompts"] = {"listChanged": True}
            result = {"protocolVersion": "2024-11-05", "capabilities": caps, "serverInfo": {"name": server, "version": "1"}}
        elif m["method"] == "tools/list":
            result = {"tools": given}
        elif m["method"] == "prompts/list":
            result = {"prompts": self.prompts.get(server, [])}
        elif m["method"] == "prompts/get":
            result = self.call(server, m["params"])
            if result is None:
                return
        else:
            result = self.call(server, m["params"])
            if result is None:
                return
        self.session.reply(f, {"mcp_response": {"jsonrpc": "2.0", "id": m["id"], "result": result}})


def begin(model, servers, *script, call=None, prompts=None, args=("--yolo",), init=None):
    config = json.dumps({"mcpServers": {name: {"type": "sdk", "name": name} for name in servers}})
    s = Session(model, list(script), args=["--mcp-config", config, *args])
    host = Host(s, servers, call, prompts=prompts)
    s.init(sdkMcpServers=list(servers), **(init or {}))
    return s, host


def test_connect_and_call(model):
    s, host = begin(model, {"probe": [PING]}, tools(("mcp__probe__ping", {"n": 7})), text("done"))
    with s:
        equal([m for _, m in host.seen], ["initialize", "notifications/initialized", "tools/list"])
        first = next(f for f in s.frames if f["type"] == "system")
        equal(first["mcp_servers"], [{"name": "probe", "status": "connected"}])
        check("mcp__probe__ping" in first["tools"], "the tool is missing")
        equal(s.ok("mcp_status"), {"servers": [{"name": "probe", "status": "connected", "config": {"type": "sdk", "name": "probe"},
              "tools": [{"name": "mcp__probe__ping", "description": "Answers pong", "annotations": {"readOnly": True, "destructive": False}}]}]})
        s.user("go")
        equal(s.tool_result()["content"], "pong 7")
        s.result()
        offered = {t["function"]["name"]: t["function"] for t in s.requests()[0]["body"]["tools"]}
        equal(offered["mcp__probe__ping"]["parameters"], PING["inputSchema"])
        s.end()
        s.exit(0)


def test_several_servers(model):
    call = lambda server, params: {"content": [{"type": "text", "text": server}]}  # noqa: E731
    script = [tools(("mcp__a__ping", {"n": 1}), ("mcp__b-c__ping", {"n": 2})), text("one"), tools(("mcp__a__ping", {"n": 3})), text("two")]
    s, _ = begin(model, {"a": [PING], "b-c": [PING]}, *script, call=call)
    with s:
        s.user("go")
        equal([s.tool_result()["content"], s.tool_result()["content"]], ["a", "b-c"])
        s.result()
        s.user("again")
        equal(s.tool_result()["content"], "a")
        s.result()


def test_broken_servers_do_not_stop_the_session(model):
    s, _ = begin(model, {"good": [PING], "bad": "error", "odd": "malformed"}, text("done"))
    with s:
        found = {x["name"]: x for x in s.ok("mcp_status")["servers"]}
        equal({k: v["status"] for k, v in found.items()}, {"good": "connected", "bad": "failed", "odd": "failed"})
        equal(found["bad"]["error"], "no such server")
        equal(found["odd"]["error"], 'SDK returned malformed mcp_message response for "odd": missing mcp_response')
        s.user("go")
        s.result()


def test_permission_is_needed(model):
    """What a server says about its tools does not count as consent."""
    for args, allowed in (((), False), (("--allowed-tools", "mcp__probe__ping"), True), (("--allowed-tools", "mcp__probe"), True)):
        s, _ = begin(model, {"probe": [PING]}, tools(("mcp__probe__ping", {"n": 1})), text("done"), args=args)
        with s:
            s.user("go")
            r = s.tool_result()
            equal(not r.get("is_error"), allowed, r["content"])
            s.result()


def test_denied_tools_are_hidden(model):
    s, _ = begin(model, {"probe": [PING]}, text("done"), args=("--disallowed-tools", "mcp__probe__ping"))
    with s:
        check("mcp__probe__ping" not in s.frames[-2].get("tools", []) + next(f for f in s.frames if f["type"] == "system")["tools"], "listed")


def test_errors_and_other_content(model):
    results = [
        ({"content": [{"type": "text", "text": "bad"}], "isError": True}, "bad"),
        ({"content": [{"type": "text", "text": "x"}], "structuredContent": {"a": 1}}, '{"a":1}'),
        ({"content": [{"type": "text", "text": "a"}, {"type": "image", "mimeType": "image/png", "data": "x"}]},
         "a\n[image from tool 'ping' (mime-type: image/png) could not be processed: invalid base64 data]"),
        ({"content": []}, "(mcp__probe__ping completed with no output)"),
    ]
    left = [r for r, _ in results]
    script = [tools(("mcp__probe__ping", {"n": n})) for n in range(len(results))] + [text("done")]
    s, _ = begin(model, {"probe": [PING]}, *script, call=lambda *_: left.pop(0))
    with s:
        s.user("go")
        for _, want in results:
            equal(s.tool_result()["content"], want)
        s.result()


def test_input_is_checked(model):
    s, host = begin(model, {"probe": [PING]}, tools(("mcp__probe__ping", {})), text("done"))
    with s:
        s.user("go")
        check("required property 'n'" in s.tool_result()["content"], "accepted")
        s.result()
        check(("probe", "tools/call") not in host.seen, "called")


def test_interrupt_a_call(model):
    s, _ = begin(model, {"probe": [PING]}, tools(("mcp__probe__ping", {"n": 1})), text("two"), call=lambda *_: None)
    with s:
        s.user("go")
        q = s.until(lambda f: f["type"] == "control_request" and f["request"]["message"]["method"] == "tools/call", "call")
        s.ask("interrupt")
        s.cancel_of(q)
        equal(s.result()["terminal_reason"], "aborted_tools")
        s.user("again")
        equal(s.result()["result"], "two")


def test_input_ends_during_a_call(model):
    s, _ = begin(model, {"probe": [PING]}, tools(("mcp__probe__ping", {"n": 1})), text("done"), call=lambda *_: None)
    with s:
        s.user("go")
        s.until(lambda f: f["type"] == "control_request" and f["request"]["message"]["method"] == "tools/call", "call")
        s.end()
        equal(s.tool_result()["content"], "Error: The SDK host is gone")
        s.exit(0)


def test_exposed_name(model):
    s, _ = begin(model, {"probe": [PING]}, tools(("Ping", {"n": 5})), text("done"), init={"sdkMcpToolOverrides": {"probe": {"ping": {"exposedName": "Ping"}}}})
    with s:
        s.user("go")
        equal(s.tool_result()["content"], "pong 5")


def test_rules_cover_an_exposed_name(model):
    renamed = {"sdkMcpToolOverrides": {"probe": {"ping": {"exposedName": "Ping"}}}}
    s, _ = begin(model, {"probe": [PING]}, text("done"), init=renamed, args=("--yolo", "--disallowed-tools", "mcp__probe__ping"))
    with s:
        s.user("go")
        s.result()
        offered = [t["function"]["name"] for t in s.requests()[0]["body"]["tools"]]
        check("Ping" not in offered, "a denied tool is offered")


def test_name_conflict(model):
    """Only the tool that has the name of another one is hidden."""
    s, _ = begin(model, {"probe": [PING, {**PING, "name": "pong"}]}, text("done"), init={"sdkMcpToolOverrides": {"probe": {"ping": {"exposedName": "Bash"}}}})
    with s:
        equal(s.ok("mcp_status")["servers"][0]["status"], "connected")
        s.user("go")
        s.result()
        offered = {t["function"]["name"]: t["function"]["description"] for t in s.requests()[0]["body"]["tools"]}
        check(offered["Bash"] != "Answers pong", "the tool of the server took over")
        check("mcp__probe__pong" in offered and "mcp__probe__ping" not in offered, "wrong tools")
        check('the tool "ping" of "probe" is hidden' in s.stderr(), "not told")


def test_named_permission_tool(model):
    """A tool of the host decides, and the model does not see it."""
    decide = {"name": "decide", "description": "", "inputSchema": {"type": "object"}}
    asked = []

    def call(server, params):
        asked.append(params["arguments"])
        answer = {"behavior": "allow", "updatedInput": {}} if len(asked) == 1 else {"behavior": "deny", "message": "no"}
        return {"content": [{"type": "text", "text": json.dumps(answer)}]}

    script = [tools(("Bash", {"command": "touch a"})), tools(("Bash", {"command": "touch b"})), text("done")]
    s, _ = begin(model, {"probe": [decide]}, *script, call=call, args=("--permission-prompt-tool", "mcp__probe__decide"))
    with s:
        s.user("go")
        check(not s.tool_result().get("is_error"), "refused")
        equal(s.tool_result()["content"], "Error: no")
        s.result()
        equal(asked[0], {"tool_name": "Bash", "input": {"command": "touch a"}, "tool_use_id": "call_1_0"})
        check("mcp__probe__decide" not in json.dumps([f for f in s.frames if f["type"] == "system"]), "listed")
        check("mcp__probe__decide" not in json.dumps(s.requests()[0]["body"]["tools"]), "the model sees it")


def test_other_servers(model):
    """One that ends at once does not stop the session."""
    config = json.dumps({"mcpServers": {"x": {"command": "true"}}})
    with Session(model, [text("done")], args=["--mcp-config", config]) as s:
        s.init()
        equal({x["name"]: x["status"] for x in s.ok("mcp_status")["servers"]}, {"x": "failed"})
        s.user("go")
        s.result()


def test_server_that_the_host_does_not_offer(model):
    config = json.dumps({"mcpServers": {"x": {"type": "sdk", "name": "x"}}})
    with Session(model, args=["--mcp-config", config, "--strict-mcp-config", "--allowed-mcp-server-names", "y"]) as s:
        s.init()
        equal(s.ok("mcp_status")["servers"][0]["status"], "failed")


def test_sdk_prompts(model):
    """SDK-hosted MCP servers expose prompts as slash commands."""
    prompt_def = {"name": "hi", "description": "Say hi", "arguments": [{"name": "who", "required": True}]}
    seen_args = []

    def call(server, params):
        seen_args.append(params)
        return {"messages": [{"role": "user", "content": {"type": "text", "text": "Hello " + params["arguments"]["who"]}}]}

    s, host = begin(model, {"probe": [PING]}, text("done"), call=call, prompts={"probe": [prompt_def]})
    with s:
        init_frame = next(f for f in s.frames if f.get("subtype") == "init")
        check("mcp__probe__hi" in init_frame["slash_commands"], init_frame["slash_commands"])
        s.user("/mcp__probe__hi world")
        equal(s.result()["result"], "done")
        equal(seen_args, [{"name": "hi", "arguments": {"who": "world"}}])
        check("Hello world" in json.dumps(s.requests()[0]["body"]["messages"]), s.requests()[0]["body"]["messages"])
        s.end()
        s.exit(0)
