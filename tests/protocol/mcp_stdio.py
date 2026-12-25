"""MCP servers that are programs, and what happens when they misbehave."""

import json
import os
import signal
import sys
import time

from harness import Session, check, equal, text, tools

SERVER = os.path.realpath(os.path.join(os.path.dirname(__file__), "../fixtures/mcp/server.py"))
# Tools are declared, which keeps the scripts short.
EAGER = {"mcp": {"lazyLoad": False}}
BUDGET = "QODERCLI_MCP_INIT_BUDGET_MS"


def config(*words, **more):
    return {"command": sys.executable, "args": [SERVER, *words], **more}


def begin(model, servers, *script, args=("--yolo",), settings=None, env=None, init=True, **more):
    s = Session(model, list(script) or [text("done")], args=args, settings={**EAGER, "mcpServers": servers, **(settings or {})}, env=env, **more)
    if init:
        s.init()
    return s


def statuses(s):
    return {x["name"]: x["status"] for x in s.ok("mcp_status")["servers"]}


def server_of(s, name):
    return next(x for x in s.ok("mcp_status")["servers"] if x["name"] == name)


def settled(s, name, *wanted, timeout=12):
    end = time.monotonic() + timeout
    while True:
        x = server_of(s, name)
        if x["status"] in wanted:
            return x
        check(time.monotonic() < end, "%s is still %s" % (name, x["status"]))
        time.sleep(0.05)


def alive(path):
    out = []
    for line in open(path):
        try:
            os.kill(int(line), 0)
            out.append(int(line))
        except ProcessLookupError:
            pass
    return out


def offered(s, number=0):
    return [t["function"]["name"] for t in s.requests()[number]["body"].get("tools", [])]


def test_many_calls(model):
    s = begin(model, {"fake": config()}, tools(("mcp__fake__add", {"a": "2", "b": "3", "list": ["4"]}), ("mcp__fake__odd_keys", {"a_b": "x"}), ("mcp__fake__roots", {})), text("done"))
    with s:
        s.user("go")
        equal(s.tool_result()["content"], '{"a": 2, "b": 3, "list": [4]}\n5')
        equal(s.tool_result()["content"], '{"a b": "x"}')
        roots = json.loads(s.tool_result()["content"])["roots"]
        equal(roots, [{"uri": "file://" + s.cwd, "name": "ws"}])
        s.result()
        s.end()
        s.exit(0)


def test_all_kinds_of_servers(model):
    """One that does not work does not touch the others."""
    s = begin(model, {
        "fine": config("names=echo"), "modern": config("modern", "names=echo"), "garbage": config("garbage", "names=echo"),
        "crash": config("crash"), "gone": {"command": "/no/such/program"}, "leaves": config("exit-on-unknown", "names=echo"),
        "again": config("repeat-cursor"), "pages": config("pages=4"), "off": config(disabled=True),
    }, tools(*[("mcp__%s__echo" % n, {"text": n}) for n in ("fine", "modern", "garbage", "leaves")]), text("done"))
    with s:
        equal(statuses(s), {"fine": "connected", "modern": "connected", "garbage": "connected", "crash": "failed", "gone": "failed",
                            "leaves": "connected", "again": "connected", "pages": "connected", "off": "disabled"})
        check("no luck today" in server_of(s, "crash")["error"], "the reason is missing")
        check("same cursor twice" in server_of(s, "again")["error"], "the reason is missing")
        equal(len(server_of(s, "pages")["tools"]), 17)
        s.user("go")
        for n in ("fine", "modern", "garbage", "leaves"):
            equal(s.tool_result()["content"], n)
        s.result()


def test_silent_about_unknown_methods(model):
    with begin(model, {"fake": config("ignore-unknown", "names=echo")}) as s:
        settled(s, "fake", "connected")


def test_dies_during_a_call(model):
    s = begin(model, {"fake": config(), "other": config("names=echo")}, tools(("mcp__fake__die", {}), ("mcp__other__echo", {"text": "still here"})), text("one"), text("two"))
    with s:
        s.user("go")
        r = s.tool_result()
        check(r["is_error"] and "Error: " in r["content"], r)
        equal(s.tool_result()["content"], "still here")
        s.result()
        equal(statuses(s), {"fake": "failed", "other": "connected"})
        s.user("more")
        s.result()
        check("mcp__fake__die" not in offered(s, 2) and "mcp__other__echo" in offered(s, 2), "wrong tools")


def test_interrupt(model):
    with begin(model, {"fake": config("log=${HOME}/log")}, tools(("mcp__fake__slow", {"seconds": 30})), text("done")) as s:
        s.user("go")
        path = os.path.join(s.base, "home/log")
        lines = lambda: [json.loads(x) for x in open(path)]  # noqa: E731
        end = time.monotonic() + 10
        while not any(m.get("method") == "tools/call" for m in lines()):
            check(time.monotonic() < end, "not called")
            time.sleep(0.02)
        begin_at = time.monotonic()
        s.ask("interrupt")
        equal(s.result()["terminal_reason"], "aborted_tools")
        check(time.monotonic() - begin_at < 3, "took too long")
        call = next(m for m in lines() if m.get("method") == "tools/call")
        end = time.monotonic() + 3
        while not any(m.get("method") == "notifications/cancelled" and m["params"]["requestId"] == call["id"] for m in lines()):
            check(time.monotonic() < end, "the server was not told")
            time.sleep(0.02)


def test_timeouts(model):
    """Progress does not move the hard limit, but the one for silence."""
    script = [tools(("mcp__a__slow", {"seconds": 20, "progress": True}), ("mcp__b__slow", {"seconds": 20}), ("mcp__b__slow", {"seconds": 1.6, "progress": True})), text("done")]
    s = begin(model, {"a": config(timeout=1200), "b": config()}, *script, env={"QODER_MCP_TOOL_IDLE_TIMEOUT": "1000"})
    with s:
        s.user("go")
        got = [s.tool_result()["content"] for _ in range(3)]
        check("timed out" in got[0] and "1200" in got[0], got[0])
        check("no response or progress for 1000 ms" in got[1], got[1])
        equal(got[2], "finally")


def test_nothing_is_left(model):
    """Also not a server that ignores being asked to go."""
    for how in ("end", "term", "kill-turn"):
        servers = {"a": config("pid=${HOME}/pids"), "b": config("stubborn", "pid=${HOME}/pids")}
        with begin(model, servers, tools(("mcp__a__slow", {"seconds": 60})), text("done")) as s:
            pids = os.path.join(s.base, "home/pids")
            equal(len(alive(pids)), 2)
            if how == "end":
                s.end()
                s.exit(0)
            else:
                if how == "kill-turn":
                    s.user("go")
                    s.asked(1)
                s.process.send_signal(signal.SIGTERM)
                s.process.wait(8)
            equal(alive(pids), [], how)


def test_slow_server_does_not_hold_the_first_turn(model):
    servers = {"slow": config("slow=6", "names=echo"), "fast": config("names=echo")}
    started = time.monotonic()
    with begin(model, servers, text("one"), text("two"), env={BUDGET: "2500"}) as s:
        s.user("go")
        s.result()
        check(time.monotonic() - started < 4, "waited too long")
        equal(offered(s, 0)[-1], "mcp__fast__echo")
        settled(s, "slow", "connected")
        s.user("more")
        s.result()
        check("mcp__slow__echo" in offered(s, 1), "the tool is missing")


def test_list_changes(model):
    s = begin(model, {"fake": config()}, tools(("mcp__fake__change", {})), tools(("Bash", {"command": "sleep 0.3"})), tools(("mcp__fake__later", {})), text("done"))
    with s:
        s.user("go")
        s.result()
        check("mcp__fake__later" not in offered(s, 0) and "mcp__fake__later" in offered(s, 2), "wrong tools")
        check(any("later it is" in json.dumps(f) for f in s.frames), "not called")


def test_results(model):
    script = [tools(("mcp__fake__fail", {}), ("mcp__fake__refuse", {}), ("mcp__fake__empty", {}), ("mcp__fake__structured", {}), ("mcp__fake__mixed", {}), ("mcp__fake__big", {}), ("mcp__fake__big", {"json": True})), text("done")]
    with begin(model, {"fake": config()}, *script) as s:
        s.user("go")
        r = [s.tool_result() for _ in range(7)]
        equal((r[0]["is_error"], r[0]["content"]), (True, "it did not work"))
        check(r[1]["is_error"] and "refused by the server" in r[1]["content"], r[1])
        equal(r[2]["content"], "(mcp__fake__empty completed with no output)")
        equal([b["type"] for b in r[3]["content"]], ["text", "image"])
        equal(r[3]["content"][0]["text"], '{"b":1,"a":[true,null]}')
        mixed = r[4]["content"] if isinstance(r[4]["content"], str) else "\n".join(b["text"] for b in r[4]["content"])
        check("abc" in mixed and "[Resource from fake at file:///r.txt] from a resource" in mixed and "[Resource link: A link] file:///l (about it)" in mixed, mixed)
        check("[Audio from fake] Binary content (audio/wav, 9 bytes) saved to " in mixed, mixed)
        path = mixed.split("saved to ")[1].split()[0]
        equal(open(path, "rb").read(), b"\x00\x01\x02 bytes")
        for x in r[5:]:
            check(len(x["content"]) < 4000, "not cut")
        saved = [w for w in r[5]["content"].split() if "tool-results" in w][0].rstrip(".,:")
        equal(len(open(saved).read()), 100000)


def test_secrets_stay_inside(model):
    """The values of variables reach the server and nothing else."""
    servers = {"fake": config(env={"KEY": "${MY_KEY}", "OTHER": "${NOT_SET:-fallback}"}), "bad": {"command": "/no/such", "args": ["${MY_KEY}"], "env": {"K": "${MY_KEY}"}}}
    s = begin(model, servers, tools(("mcp__fake__env", {"name": "OTHER"}), ("Bash", {"command": "ls -R $HOME"})), text("done"), env={"MY_KEY": "sesame-99"})
    with s:
        s.user("go")
        equal(s.tool_result()["content"], "fallback")
        s.result()
        s.ok("mcp_status")
        check("sesame-99" not in json.dumps(s.frames) + s.stderr() + json.dumps([r["body"] for r in s.requests()]), "a secret leaked")
        for folder, _, names in os.walk(os.path.join(s.base, "config")):
            for n in names:
                check(b"sesame-99" not in open(os.path.join(folder, n), "rb").read(), "a secret is in " + n)


def test_hooks_see_no_secrets(model):
    """Servers in the settings: hooks and the status get what is written there."""
    server = config("names=echo", "token=${MY_KEY}", env={"KEY": "$MY_KEY"})
    s = begin(model, {"fake": server}, tools(("mcp__fake__echo", {"text": "x"})), text("done"), env={"MY_KEY": "sesame-99"}, init=False)
    with s:
        s.init(hooks={"PreToolUse": [{"matcher": None, "hookCallbackIds": ["h"]}]})
        s.user("go")
        q = s.incoming_request("hook_callback")
        equal(q["request"]["input"]["mcp_context"]["args"], server["args"])
        s.reply(q)
        s.result()
        s.ok("mcp_status")
        check("sesame-99" not in json.dumps(s.frames), "a secret leaked")


def test_sdk_server_in_a_file(model):
    """A project cannot stop the program with a server that needs an SDK."""
    files = {".mcp.json": json.dumps({"mcpServers": {"x": {"type": "sdk"}, "y": config("names=echo")}})}
    with Session(model, [text("done")], text_prompt="go", sdk=False, files=files, settings=EAGER) as s:
        s.exit(0)
        check("mcp__y__echo" in offered(s), "the other server is missing")
        check('Ignoring MCP server "x" from .mcp.json' in s.stderr(), s.stderr())
    argument = json.dumps({"mcpServers": {"x": {"type": "sdk"}}})
    with Session(model, [text("done")], text_prompt="go", sdk=False, args=["--mcp-config", argument]) as s:
        s.exit(1)


def test_without_the_sdk(model):
    with Session(model, [text("done")], text_prompt="go", args=["--mcp-config", json.dumps({"mcpServers": {"x": config("names=echo")}})], settings=EAGER) as s:
        s.exit(0)
        check("mcp__x__echo" in offered(s), "the tool is missing")


def test_policy(model):
    """Servers can be left out by settings and by the command line."""
    servers = {n: config("names=echo") for n in ("a", "b", "c")}
    settings = {"mcp": {"lazyLoad": False, "excluded": ["b"]}}
    with begin(model, servers, settings=settings) as s:
        equal(statuses(s), {"a": "connected", "b": "failed", "c": "connected"})
    # The command line replaces both lists.
    with begin(model, servers, args=("--yolo", "--allowed-mcp-server-names", "a,b"), settings=settings) as s:
        equal(statuses(s), {"a": "connected", "b": "connected", "c": "failed"})


def test_policy_cannot_be_lifted(model):
    """Asking for a connection does not start what the settings forbid."""
    settings = {"mcp": {"lazyLoad": False, "excluded": ["b"]}}
    with begin(model, {"b": config("names=echo")}, settings=settings) as s:
        why = s.error("mcp_reconnect", serverName="b")
        check("mcp.excluded" in why, why)
        s.ok("mcp_toggle", serverName="b", enabled=False)
        why = s.error("mcp_toggle", serverName="b", enabled=True)
        check("mcp.excluded" in why, why)
        equal(statuses(s), {"b": "failed"})


def test_pinned_version(model):
    """A version that the user asks for is the only one."""
    servers = {"same": config("names=echo", protocolVersion="2025-06-18"), "other": config("version=2025-03-26", protocolVersion="2025-06-18")}
    with begin(model, servers) as s:
        equal(statuses(s), {"same": "connected", "other": "failed"})
        check("2025-03-26" in server_of(s, "other")["error"], "the reason is missing")


def test_no_consent_by_the_server(model):
    """`readOnlyHint` and `trust` in a project file grant nothing."""
    s = begin(model, {"fake": config("names=echo")}, tools(("mcp__fake__echo", {"text": "x"})), text("done"), args=())
    with s:
        s.user("go")
        r = s.tool_result()
        check(r["is_error"], r)
        s.result()


def test_control_requests(model):
    """`mcp_set_servers`, `mcp_toggle` and `mcp_reconnect`."""
    with begin(model, {"a": config("names=echo", "pid=${HOME}/pids")}, text("one"), text("two")) as s:
        r = s.ok("mcp_set_servers", servers={"d": config("names=add"), "e": {"command": "/no/such"}, "a": config("names=add")})
        equal((r["added"], r["removed"], sorted(r["errors"])), (["d"], [], ["a", "e"]))
        s.user("go")
        s.result()
        check("mcp__d__add" in offered(s, 0), "the tool is missing")
        # Also a change that does not touch the connection counts.
        r = s.ok("mcp_set_servers", servers={"d": config("names=add", disabled=True)})
        equal((sorted(r["removed"]), statuses(s)["d"]), (["d", "e"], "disabled"))
        r = s.ok("mcp_set_servers", servers={})
        equal(r["removed"], ["d"])
        equal(statuses(s), {"a": "connected"})


def test_prompts_list_and_run(model):
    """Paged prompts/list, init slash_commands, arguments, resources and roles."""
    s = begin(model, {"t": config("prompts", "prompt-pages=3", "names=echo")}, text("MCP-PROMPT-OK"), text("greeted"), text("spaced"), text("res"), text("dlg"), init=False)
    with s:
        init_res = s.init()
        init_frame = next(f for f in s.frames if f.get("subtype") == "init")
        for cmd in ("mcp__t__hi", "mcp__t__greet", "mcp__t__Space-Name", "mcp__t__resource", "mcp__t__dialogue"):
            check(cmd in init_frame["slash_commands"], (cmd, init_frame["slash_commands"]))
            check(any(c["name"] == cmd for c in init_res["commands"]), (cmd, init_res["commands"]))
        spaced = next(c for c in init_res["commands"] if c["name"] == "mcp__t__Space-Name")
        equal(spaced["description"], "Invoke prompt Space-Name")

        s.user("/mcp__t__hi")
        equal(s.result()["result"], "MCP-PROMPT-OK")
        m0 = json.dumps(s.requests()[0]["body"]["messages"])
        check("Reply with exactly: MCP-PROMPT-OK" in m0 and '\\"Reply with exactly: MCP-PROMPT-OK\\"' not in m0, m0)

        s.user('/mcp__t__greet --greeting="Hey there" "Ada Lovelace"')
        s.result()
        check("Hey there, Ada Lovelace!" in json.dumps(s.requests()[1]["body"]["messages"]), s.requests()[1]["body"]["messages"])

        s.user("/mcp__t__Space-Name")
        s.result()
        check("spaced ok" in json.dumps(s.requests()[2]["body"]["messages"]), s.requests()[2]["body"]["messages"])

        s.user("/mcp__t__resource")
        s.result()
        m3 = json.dumps(s.requests()[3]["body"]["messages"])
        check("[Resource from t at file:///doc.txt] DOC-42" in m3, m3)

        s.user("/mcp__t__dialogue")
        s.result()
        msgs = s.requests()[4]["body"]["messages"]
        tail = [(m["role"], m["content"]) for m in msgs[-3:]]
        equal(tail[0][0], "user")
        check("Step 1" in json.dumps(tail[0][1]), tail)
        equal(tail[1][0], "assistant")
        check("Ready" in json.dumps(tail[1][1]), tail)
        equal(tail[2][0], "user")
        check("Step 2" in json.dumps(tail[2][1]), tail)


def test_prompts_errors_never_reach_model(model):
    """Missing args, unsupported content, unknown prompt/server and policy errors."""
    servers = {
        "t": config("prompts", "names=echo"),
        "down": config("crash"),
        "off": config("prompts", "names=echo", disabled=True),
        "blocked": config("prompts", "names=echo"),
    }
    s = begin(model, servers, text("should never run"), args=("--yolo", "--allowed-mcp-server-names", "t,down,off"))
    with s:
        init_frame = next(f for f in s.frames if f.get("subtype") == "init")
        check("mcp__t__hi" in init_frame["slash_commands"], init_frame["slash_commands"])
        check("mcp__blocked__hi" not in init_frame["slash_commands"], init_frame["slash_commands"])
        check("mcp__off__hi" not in init_frame["slash_commands"], init_frame["slash_commands"])

        cases = [
            ("/mcp__t__greet", "Missing required argument(s): --name"),
            ("/mcp__t__pair one", "Missing required argument(s): --second"),
            ("/mcp__t__fail", "prompt boom"),
            ("/mcp__t__image", "image"),
            ("/mcp__t__trailing-assistant", "assistant"),
            ("/mcp__t__nope", "Unknown MCP prompt"),
            ("/mcp__down__hi", "not connected"),
            ("/mcp__off__hi", "disabled"),
            ("/mcp__blocked__hi", "mcp.allowed"),
            ("/mcp__missing__hi", "not found"),
            ("/mcp__malformed", "Invalid MCP prompt"),
            ("/mcp__t__", "Invalid MCP prompt"),
        ]
        for prompt_text, expected in cases:
            s.user(prompt_text)
            r = s.result()
            check(r["is_error"] and r["subtype"] == "error_during_execution", (prompt_text, r))
            check(expected in " ".join(r.get("errors") or []), (prompt_text, expected, r))
        equal(len(s.requests()), 0)

    # --strict-mcp-config ignores servers from settings.json.
    with Session(
        model,
        [text("never")],
        text_prompt="/mcp__t__hi",
        args=["--strict-mcp-config", "--mcp-config", json.dumps({"mcpServers": {}})],
        settings={**EAGER, "mcpServers": {"t": config("prompts", "names=echo")}},
    ) as strict_s:
        strict_s.exit(1)
        equal(len(strict_s.requests()), 0)


def test_prompts_list_changed(model):
    """notifications/prompts/list_changed updates available slash prompts."""
    s = begin(model, {"t": config("prompts", "names=change_prompts")}, tools(("mcp__t__change_prompts", {})), text("updated"), text("ran"))
    with s:
        s.user("/mcp__t__later_prompt")
        check(s.result()["is_error"], "should not exist yet")
        s.user("trigger")
        s.result()
        # Wait briefly for the notification-driven prompts/list refresh.
        end = time.monotonic() + 5
        while True:
            s.user("/mcp__t__later_prompt")
            r = s.result()
            if not r["is_error"]:
                break
            check(time.monotonic() < end, "prompts/list_changed did not refresh")
            time.sleep(0.05)
        check("Later prompt text" in json.dumps(s.requests()[-1]["body"]["messages"]), s.requests()[-1]["body"]["messages"])


def test_handshake_and_list_separate_timeouts(model):
    """Handshake and initial tools/list each get a full MCP_TIMEOUT budget."""
    s = begin(
        model,
        {"slow": config("slow=0.55", "slow-list=0.55", "names=echo")},
        tools(("mcp__slow__echo", {"text": "still-there"})),
        text("done"),
        env={"MCP_TIMEOUT": "900"},
    )
    with s:
        info = settled(s, "slow", "connected")
        equal([t["name"] for t in info["tools"]], ["mcp__slow__echo"])
        s.user("go")
        equal(s.tool_result()["content"], "still-there")
        s.result()
