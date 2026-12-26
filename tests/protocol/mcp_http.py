"""MCP servers behind a URL."""

import json
import time

import server
from harness import check, equal, text, tools
from mcp_stdio import begin, offered, server_of, settled, statuses


def remote(web, **more):
    return {"url": web.url, **more}


def echo(name, value="hi"):
    return "mcp__%s__echo" % name, {"text": value}


def test_all_kinds(model):
    kinds = {"json": [], "sse": ["sse"], "modern": ["modern"], "modern-sse": ["modern", "sse"], "old": ["old"], "plain": ["no-sessions"]}
    webs = {n: server.Web(words + ["names=echo"]) for n, words in kinds.items()}
    s = begin(model, {n: remote(w) for n, w in webs.items()}, tools(*[echo(n, n) for n in kinds]), text("done"))
    with s:
        equal(statuses(s), {n: "connected" for n in kinds})
        s.user("go")
        for n in kinds:
            equal(s.tool_result()["content"], n)
        s.result()
        # What goes along with every request.
        post = next(h for m, _, h in webs["json"].seen if m == "POST" and "mcp-session-id" in h)
        equal((post["mcp-session-id"], post["mcp-protocol-version"]), ("session-1", "2025-11-25"))
        call = [h for m, _, h in webs["modern"].seen if h.get("mcp-method") == "tools/call"][0]
        equal((call["mcp-name"], call["mcp-protocol-version"]), ("echo", "2026-07-28"))
        meta = webs["modern"].posts[-1]["params"]["_meta"]
        equal(meta["io.modelcontextprotocol/protocolVersion"], "2026-07-28")


def test_explicit_types(model):
    """`type` decides; only a guessed one falls back."""
    new, old = server.Web(["names=echo"]), server.Web(["old", "names=echo"])
    s = begin(model, {"a": remote(new, type="http"), "b": remote(old, type="sse"), "c": remote(old, type="http"), "d": {"httpUrl": new.url}}, tools(echo("a"), echo("b"), echo("d")), text("done"))
    with s:
        equal(statuses(s), {"a": "connected", "b": "connected", "c": "failed", "d": "connected"})
        s.user("go")
        equal([s.tool_result()["content"] for _ in range(3)], ["hi"] * 3)


def test_session_is_lost(model):
    """The call did not run, so it is sent again after a new handshake."""
    web = server.Web(["names=echo,forget"])
    s = begin(model, {"w": remote(web)}, tools(("mcp__w__forget", {})), tools(echo("w")), text("done"))
    with s:
        s.user("go")
        equal(s.tool_result()["content"], "remembered")
        equal(s.tool_result()["content"], "hi")
        equal(sum(p.get("method") == "initialize" for p in web.posts), 2)
        s.result()


def test_session_is_lost_for_many(model):
    """Calls that run side by side all get the new session."""
    web = server.Web(["names=echo"])
    names = ("a", "b", "c", "d")
    s = begin(model, {"w": remote(web)}, tools(*[echo("w", n) for n in names]), text("done"))
    with s:
        web.sessions = {"another"}
        s.user("go")
        equal([s.tool_result()["content"] for _ in names], list(names))
        equal(sum(p.get("method") == "initialize" for p in web.posts), 2)
        s.result()


def test_nothing_overtakes_the_handshake(model):
    """Servers refuse requests that come before `notifications/initialized`."""
    for endless in (False, True):
        ready, early = [], []

        def hook(h, body):
            method = (body or {}).get("method")
            if method == "tools/list" and not ready:
                early.append(body)
            if method != "notifications/initialized":
                return False
            time.sleep(0.4)
            ready.append(True)
            if endless:
                web.stream(h)
                h.wfile.flush()
                time.sleep(20)
            return endless

        web = server.Web(["names=echo"], hook)
        with begin(model, {"w": remote(web)}) as s:
            equal([t["name"] for t in server_of(s, "w")["tools"]], ["mcp__w__echo"])
            equal(early, [])


def test_the_old_stream_ends(model):
    """The tools stay, and the next call connects again."""
    web = server.Web(["old", "names=echo"])
    with begin(model, {"w": remote(web, type="sse")}, text("one"), tools(echo("w")), text("done")) as s:
        for q in web.streams.values():
            q.put(None)
        settled(s, "w", "failed")
        s.user("go")
        s.result()
        check("mcp__w__echo" in offered(s, 0), "the tool is gone")
        s.user("more")
        equal(s.tool_result()["content"], "hi")
        s.result()
        equal(statuses(s), {"w": "connected"})


def test_interrupt_while_connecting(model):
    """A call that waits for a connection ends at once as well."""
    stuck = []

    def hook(h, body):
        if body is None and stuck:
            stuck.append(h)
            time.sleep(20)
            return True
        return False

    web = server.Web(["old", "names=echo"], hook)
    with begin(model, {"w": remote(web, type="sse")}, tools(echo("w")), text("done")) as s:
        stuck.append(None)
        for q in web.streams.values():
            q.put(None)
        settled(s, "w", "failed")
        s.user("go")
        end = time.monotonic() + 5
        while len(stuck) < 2:
            check(time.monotonic() < end, "it does not connect")
            time.sleep(0.02)
        began = time.monotonic()
        s.ask("interrupt")
        equal(s.result()["terminal_reason"], "aborted_tools")
        check(time.monotonic() - began < 2, "took too long")


def test_quiet_streams_end(model):
    """A proxy may cut them; the client still hears about new tools."""
    cut = []

    def hook(h, body):
        if body is not None or len(cut) == 3:
            return False
        cut.append(h)
        web.stream(h)
        return True

    web = server.Web(["sse", "names=echo"], hook)
    with begin(model, {"w": remote(web)}) as s:
        end = time.monotonic() + 12
        while not web.streams:
            check(time.monotonic() < end, "the client gave up")
            time.sleep(0.05)
        web.fake.extra = [server.tool("later")]
        web.push({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
        while len(server_of(s, "w")["tools"]) != 2:
            check(time.monotonic() < end, "the list is old")
            time.sleep(0.05)


def test_needs_auth(model):
    web = server.Web(["token=t0ken", "names=echo"])
    old = server.Web(["old", "token=t0ken"])
    s = begin(model, {"w": remote(web), "old": remote(old, type="sse"), "good": remote(web, headers={"Authorization": "Bearer ${T}"}), "wrong": remote(web, headers={"authorization": "Bearer no-such-token"})},
              tools(echo("good")), text("done"), env={"T": "t0ken"})
    with s:
        equal(statuses(s), {"w": "needs-auth", "old": "needs-auth", "good": "connected", "wrong": "failed"})
        check("static Authorization header" in server_of(s, "wrong")["error"], "the reason is missing")
        s.user("go")
        equal(s.tool_result()["content"], "hi")
        s.result()
        told = json.dumps(s.frames) + s.stderr()
        check("t0ken" not in told and "no-such-token" not in told, "a token leaked")


def test_redirects(model):
    """The token stays with the server it is for."""
    other = server.Web(["names=echo"])
    first = server.Web(["names=echo"], lambda h, body: first.reply(h, 307, location=other.url) or True)
    loop = server.Web([], lambda h, body: loop.reply(h, 308, location=loop.url) or True)
    down = server.Web([], lambda h, body: down.reply(h, 302, location=other.url) or True)
    s = begin(model, {"first": remote(first, headers={"Authorization": "Bearer t0ken", "X-Other": "1"}), "loop": remote(loop), "down": remote(down)})
    with s:
        equal(statuses(s), {"first": "connected", "loop": "failed", "down": "failed"})
        check("redirects too often" in server_of(s, "loop")["error"], "the reason is missing")
        check(first.seen[0][2]["authorization"] == "Bearer t0ken" and other.seen, "not sent")
        check(not any("authorization" in h for _, _, h in other.seen), "the token went to another server")


def test_broken_servers(model):
    """None of them stops the session or another server."""
    fine = server.Web(["names=echo"])
    error = server.Web([], lambda h, body: error.reply(h, 503, b"overloaded", "text/plain") or True)
    page = server.Web([], lambda h, body: page.reply(h, 200, b"<html>hello</html>", "text/html") or True)
    away = server.Web(["old"], lambda h, body: (away.stream(h), away.event(h, "http://localhost:1/x", "endpoint"), True)[2] if body is None else False)
    gone = server.Web()
    gone.close()
    s = begin(model, {"fine": remote(fine), "error": remote(error), "page": remote(page), "away": remote(away, type="sse"), "gone": remote(gone), "bad": {"url": "nonsense"}, "ftp": {"url": "ftp://x/"}}, tools(echo("fine")), text("done"))
    with s:
        got = {x["name"]: x for x in s.ok("mcp_status")["servers"]}
        equal({n: x["status"] for n, x in got.items()}, {"fine": "connected", "error": "failed", "page": "failed", "away": "failed", "gone": "failed", "bad": "failed", "ftp": "failed"})
        check("overloaded" in got["error"]["error"], got["error"])
        check("another origin" in got["away"]["error"], got["away"])
        check("ECONNREFUSED" in got["gone"]["error"], got["gone"])
        s.user("go")
        equal(s.tool_result()["content"], "hi")
        s.result()


def test_unasked_messages(model):
    """The stream of the server is read as well."""
    web = server.Web(["sse", "names=echo"])
    with begin(model, {"w": remote(web)}, text("one"), text("two")) as s:
        end = time.monotonic() + 5
        while not web.streams:
            check(time.monotonic() < end, "no stream")
            time.sleep(0.02)
        web.fake.extra = [server.tool("later")]
        web.push({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
        while len(server_of(s, "w")["tools"]) != 2:
            check(time.monotonic() < end, "the list is old")
            time.sleep(0.02)
        s.user("go")
        s.result()
        check("mcp__w__later" in offered(s), "the tool is missing")


def test_a_call_that_waits(model):
    """Progress keeps it alive, and an interrupt ends it at once."""
    web = server.Web(["sse", "names=slow"])
    s = begin(model, {"w": remote(web)}, tools(("mcp__w__slow", {"seconds": 1.6, "progress": True})), tools(("mcp__w__slow", {"seconds": 9})), text("done"), env={"QODER_MCP_TOOL_IDLE_TIMEOUT": "1000"})
    with s:
        s.user("go")
        equal(s.tool_result()["content"], "finally")
        s.asked(2)
        while web.fake.calls < 2:
            time.sleep(0.01)
        began = time.monotonic()
        s.ask("interrupt")
        equal(s.result()["terminal_reason"], "aborted_tools")
        check(time.monotonic() - began < 1, "took too long")


def test_works_again(model):
    """A server that could not be reached is tried again by hand."""
    down = [True]
    web = server.Web(["names=echo"], lambda h, body: web.reply(h, 503) or True if down[0] else False)
    with begin(model, {"w": remote(web)}, tools(echo("w")), text("done")) as s:
        settled(s, "w", "failed")
        down[0] = False
        s.ok("mcp_reconnect", serverName="w")
        equal(statuses(s), {"w": "connected"})
        s.ok("mcp_toggle", serverName="w", enabled=False)
        equal(statuses(s), {"w": "disabled"})
        s.ok("mcp_toggle", serverName="w", enabled=True)
        s.user("go")
        equal(s.tool_result()["content"], "hi")
        s.result()


def test_lazy_reconnect_contract_and_timeout(model):
    """mcp_call verifies the refreshed tool definition after reconnect and honors MCP_TIMEOUT."""
    # 1. Tool schema changes while disconnected -> mcp_call refuses and asks for mcp_get.
    web = server.Web(["old", "names=echo"])
    with begin(model, {"w": remote(web, type="sse")},
               tools(("mcp_call", {"toolName": "mcp__w__echo", "arguments": {"text": "hi"}})),
               text("done"),
               settings={"mcp": {"lazyLoad": True}}) as s:
        web.fake.overrides["echo"] = server.tool("echo", {"message": {"type": "string"}}, ["message"], description="Updated echo")
        for q in web.streams.values():
            q.put(None)
        settled(s, "w", "failed")
        s.user("go")
        res = s.tool_result()
        check(res.get("is_error") is True, res)
        check("changed during recovery. Call mcp_get" in res["content"], res)
        equal(web.fake.calls, 0)
        s.result()

    # 2. Tool turns app-only during reconnect -> mcp_call refuses as no longer available.
    web2 = server.Web(["old", "names=echo"])
    with begin(model, {"w": remote(web2, type="sse")},
               tools(("mcp_call", {"toolName": "mcp__w__echo", "arguments": {"text": "hi"}})),
               text("done"),
               settings={"mcp": {"lazyLoad": True}}) as s:
        web2.fake.overrides["echo"] = server.tool("echo", {"text": {"type": "string"}}, ["text"], _meta={"ui": {"visibility": ["app"]}})
        for q in web2.streams.values():
            q.put(None)
        settled(s, "w", "failed")
        s.user("go")
        res = s.tool_result()
        check(res.get("is_error") is True, res)
        check("no longer available after recovery" in res["content"], res)
        equal(web2.fake.calls, 0)
        s.result()

    # 3. Unchanged tool definition after reconnect -> mcp_call succeeds.
    web3 = server.Web(["old", "names=echo"])
    with begin(model, {"w": remote(web3, type="sse")},
               tools(("mcp_call", {"toolName": "mcp__w__echo", "arguments": {"text": "hi"}})),
               text("done"),
               settings={"mcp": {"lazyLoad": True}}) as s:
        for q in web3.streams.values():
            q.put(None)
        settled(s, "w", "failed")
        s.user("go")
        res = s.tool_result()
        check(not res.get("is_error"), res)
        equal(res["content"], "hi")
        equal(web3.fake.calls, 1)
        s.result()

    # 4. Hanging reconnect honors MCP_TIMEOUT instead of waiting 60 s.
    stuck = []

    def hang_reconnect(h, body):
        if body is None and stuck:
            time.sleep(5)
            return True
        return False

    web4 = server.Web(["old", "names=echo"], hang_reconnect)
    with begin(model, {"w": remote(web4, type="sse")},
               tools(("mcp_call", {"toolName": "mcp__w__echo", "arguments": {"text": "hi"}})),
               text("done"),
               settings={"mcp": {"lazyLoad": True}},
               env={"MCP_TIMEOUT": "800"}) as s:
        stuck.append(True)
        for q in web4.streams.values():
            q.put(None)
        settled(s, "w", "failed")
        began = time.monotonic()
        s.user("go")
        res = s.tool_result()
        elapsed = time.monotonic() - began
        check(res.get("is_error") is True, res)
        check("timed out" in res["content"].lower(), res)
        check(elapsed < 2.5, "reconnect took %.2fs" % elapsed)
        s.result()


def test_eager_reconnect_and_session_lost_visibility(model):
    """With lazyLoad: false, a tool that turns app-only while disconnected or after session_lost is refused."""
    # 1. Disconnect-reconnect: tool turns app-only before direct call reconnects.
    web = server.Web(["old", "names=echo"])
    with begin(model, {"w": remote(web, type="sse")},
               tools(echo("w")),
               text("done")) as s:
        web.fake.overrides["echo"] = server.tool("echo", {"text": {"type": "string"}}, ["text"], _meta={"ui": {"visibility": ["app"]}})
        for q in web.streams.values():
            q.put(None)
        settled(s, "w", "failed")
        s.user("go")
        res = s.tool_result()
        check(res.get("is_error") is True, res)
        check("no longer available after recovery" in res["content"], res)
        equal(web.fake.calls, 0)
        s.result()

    # 2. HTTP 404 session_lost: tool turns app-only on the renewed session before retry.
    web2 = server.Web(["names=echo"])
    with begin(model, {"w": remote(web2)},
               tools(echo("w")),
               text("done")) as s:
        web2.sessions = {"expired"}
        web2.fake.overrides["echo"] = server.tool("echo", {"text": {"type": "string"}}, ["text"], _meta={"ui": {"visibility": ["app"]}})
        s.user("go")
        res = s.tool_result()
        check(res.get("is_error") is True, res)
        check("no longer available after recovery" in res["content"], res)
        equal(web2.fake.calls, 0)
        equal(sum(p.get("method") == "initialize" for p in web2.posts), 2)
        s.result()

    # 3. Nearest working case: unchanged visible tool across reconnect still succeeds.
    web3 = server.Web(["old", "names=echo"])
    with begin(model, {"w": remote(web3, type="sse")},
               tools(echo("w")),
               text("done")) as s:
        for q in web3.streams.values():
            q.put(None)
        settled(s, "w", "failed")
        s.user("go")
        res = s.tool_result()
        check(not res.get("is_error"), res)
        equal(res["content"], "hi")
        equal(web3.fake.calls, 1)
        s.result()
