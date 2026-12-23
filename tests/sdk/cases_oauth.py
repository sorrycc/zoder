"""Signing in to MCP servers, against a manager that only pretends."""

import json
import time

from harness import Session, check, equal, text

MANAGER = {"QODERCLI_ZIG_TEST_MCP_MANAGER": "1"}
NO_CALLBACK = "MCP OAuth required but no on_mcp_oauth_required callback registered"
CALLBACK = "http://localhost:3118/callback?code=secret-code&state=abc"


def begin(model, *script, env=None, **more):
    s = Session(model, list(script), env={**MANAGER, **(env or {})}, **more)
    s.init()
    return s


def status(s, name):
    return next(x["status"] for x in s.ok("mcp_status")["servers"] if x["name"] == name)


def needs(s, name, why="needs"):
    s.ok("mcp_toggle", serverName="%s:%s" % (why, name), enabled=True)


def offered(s, timeout=5):
    return s.incoming_request("mcp_oauth_required", timeout)


def no_offer(s):
    s.quiet(lambda f: f["type"] == "control_request", "request to the host")


def test_real_manager(model):
    """The one of normal sessions; more about it is in `tests/protocol`."""
    with Session(model) as s:
        s.init()
        unknown = 'unknown MCP server "x"'
        for name in ("mcp_authenticate", "mcp_reconnect"):
            equal(s.error(name, serverName="x"), unknown)
        equal(s.error("mcp_inject_token", serverName="x", token={"accessToken": "t"}), unknown)
        equal(s.error("mcp_toggle", serverName="x", enabled=True), unknown)
        equal(s.error("mcp_oauth_callback_url", serverName="x", callbackUrl=CALLBACK), 'no OAuth flow in progress for "x"')
        equal(s.ok("mcp_clear_auth", serverName="x"), None)


def test_errors(model):
    with begin(model) as s:
        for name in ("mcp_authenticate", "mcp_inject_token", "mcp_clear_auth", "mcp_reconnect", "mcp_toggle"):
            equal(s.error(name), "`serverName` is required")
        both = "`serverName` and `callbackUrl` are required"
        equal(s.error("mcp_oauth_callback_url", serverName="github"), both)
        equal(s.error("mcp_oauth_callback_url", callbackUrl=CALLBACK), both)
        equal(s.error("mcp_oauth_callback_url", serverName="github", callbackUrl=CALLBACK), 'no OAuth flow in progress for "github"')
        equal(s.error("mcp_authenticate", serverName="none"), 'unknown MCP server "none"')
        equal(s.error("mcp_authenticate", serverName="local"), 'MCP server "local" does not support OAuth')
        equal(s.error("mcp_inject_token", serverName="github", token="secret-token"), "`token` must be an object")
        equal(s.error("mcp_inject_token", serverName="github", token={}), "`token.accessToken` is required")
        equal(s.error("mcp_inject_token", serverName="none", token={"accessToken": "x"}), 'unknown MCP server "none"')
        equal(s.error("mcp_reconnect", serverName="none"), 'unknown MCP server "none"')
        equal(s.error("mcp_toggle", serverName="github"), "`enabled` must be a boolean")
        equal(s.ok("mcp_clear_auth", serverName="none"), None)


def test_sign_in(model):
    with begin(model) as s:
        equal(status(s, "github"), "needs-auth")
        r = s.ok("mcp_authenticate", serverName="github", redirectUri="http://my-host.test:9999/cb")
        equal(r["requiresUserAction"], True)
        check("redirect_uri=http://my-host.test:9999/cb" in r["authUrl"], r["authUrl"])
        equal(s.error("mcp_authenticate", serverName="github"), 'MCP OAuth flow already in progress for "github"')
        equal(s.error("mcp_oauth_callback_url", serverName="github", callbackUrl=CALLBACK.replace("abc", "xyz")), "OAuth state does not match")
        equal(s.ok("mcp_oauth_callback_url", serverName="github", callbackUrl=CALLBACK), None)
        equal(status(s, "github"), "connected")
        equal(s.ok("mcp_clear_auth", serverName="github"), None)
        equal(status(s, "github"), "needs-auth")
        equal(s.ok("mcp_authenticate", serverName="quiet"), {"requiresUserAction": False})
        s.end()
        s.exit(0)
        equal(s.stderr(), "")


def test_token_replaces_a_flow(model):
    with begin(model) as s:
        s.ok("mcp_authenticate", serverName="github")
        s.ok("mcp_inject_token", serverName="github", token={"accessToken": "secret-token", "expiresAt": 1790000000000})
        equal(status(s, "github"), "connected")
        equal(s.error("mcp_oauth_callback_url", serverName="github", callbackUrl=CALLBACK), 'no OAuth flow in progress for "github"')
        check("secret-token" not in json.dumps(s.frames) + s.stderr(), "the token leaked")


def test_switch_and_reconnect(model):
    with begin(model) as s:
        s.ok("mcp_toggle", serverName="github", enabled=False)
        equal(status(s, "github"), "disabled")
        s.ok("mcp_reconnect", serverName="github")
        equal(status(s, "github"), "connected")


def test_time_limits(model):
    with begin(model, env={"QODERCLI_ZIG_TEST_OAUTH_LIMIT_MS": "300"}) as s:
        started = time.monotonic()
        equal(s.error("mcp_authenticate", serverName="slow"), 'MCP OAuth request timed out for "slow"')
        equal(s.error("mcp_reconnect", serverName="slow"), 'MCP request timed out for "slow"')
        check(time.monotonic() - started < 3, "too slow")


def test_host_gives_up(model):
    with begin(model) as s:
        for name in ("mcp_authenticate", "mcp_reconnect"):
            asked = s.ask(name, serverName="slow")
            s.send({"type": "control_cancel_request", "request_id": asked})
            s.quiet(lambda f: f["type"] == "control_response", "reply")
        equal(status(s, "github"), "needs-auth")


def test_answered_during_a_turn(model):
    with begin(model, text("x", hang=10), text("two")) as s:
        s.user("go")
        s.asked(1)
        equal(s.ok("mcp_authenticate", serverName="github")["requiresUserAction"], True)
        s.ok("interrupt")  # does not end the flow
        s.result()
        s.ok("mcp_oauth_callback_url", serverName="github", callbackUrl=CALLBACK)


def test_session_ends_during_a_request(model):
    with begin(model) as s:
        asked = s.ask("mcp_authenticate", serverName="slow")
        s.ask("end_session")
        equal(s.response(asked)["error"], "Session ended")
        s.exit(0, 5)


def test_offer(model):
    with begin(model) as s:
        needs(s, "github")
        q = offered(s)
        equal(q["request"], {"subtype": "mcp_oauth_required", "server_name": "github", "scopes": ["repo"], "state": "abc", "redirect_uri": "http://localhost:3118/callback",
              "auth_url": "https://auth.test/authorize?state=abc&redirect_uri=http://localhost:3118/callback"})
        s.reply(q, {"callbackUrl": CALLBACK})
        time.sleep(0.1)
        equal(status(s, "github"), "connected")


def test_offer_answers(model):
    for answer, want in (({"token": {"accessToken": "secret-token"}}, "connected"), ({"code": "c", "state": "abc"}, "connected"),
                         ({"code": "c", "state": "zzz"}, "needs-auth"), ({"what": 1}, "needs-auth"), (None, "needs-auth")):
        with begin(model) as s:
            needs(s, "github")
            q = offered(s)
            s.refuse(q, "declined") if answer is None else s.reply(q, answer)
            time.sleep(0.1)
            equal(status(s, "github"), want, str(answer))
            no_offer(s)  # not offered again by itself
            if want == "needs-auth" and answer is None:
                # The refused flow is gone, so a new one can start.
                equal(s.ok("mcp_authenticate", serverName="github")["requiresUserAction"], True)


def test_offer_for_more_rights(model):
    """The server stays connected, also when the host declines."""
    with begin(model) as s:
        s.ok("mcp_inject_token", serverName="github", token={"accessToken": "x"})
        needs(s, "github", "scope")
        q = offered(s)
        equal(status(s, "github"), "connected")
        s.refuse(q, "declined")
        time.sleep(0.1)
        equal(status(s, "github"), "connected")


def test_one_offer_until_the_host_answers(model):
    with begin(model) as s:
        needs(s, "github")
        q = offered(s)
        needs(s, "gitlab")
        equal(q["request"]["server_name"], "github")
        no_offer(s)
        s.reply(q, {"callbackUrl": CALLBACK})
        equal(offered(s)["request"]["server_name"], "gitlab")


def test_host_without_a_callback(model):
    with begin(model) as s:
        needs(s, "github")
        q = offered(s)
        needs(s, "gitlab")
        s.refuse(q, NO_CALLBACK)
        no_offer(s)
        needs(s, "github")
        no_offer(s)
        equal(s.ok("mcp_authenticate", serverName="github")["requiresUserAction"], True)


def test_request_goes_before_an_offer(model):
    with begin(model) as s:
        needs(s, "github")
        q = offered(s)
        asked = s.ask("mcp_authenticate", serverName="github", redirectUri="http://mine/cb")
        s.cancel_of(q)
        r = s.response(asked)
        equal(r["subtype"], "success", str(r))
        check("http://mine/cb" in r["response"]["authUrl"], "the old flow")
        s.reply(q, {"callbackUrl": CALLBACK})  # too late, and for the wrong flow
        time.sleep(0.1)
        equal(status(s, "github"), "needs-auth")


def test_only_the_python_sdk_gets_offers(model):
    with begin(model, env={"QODER_AGENT_SDK_ENTRYPOINT": "sdk-ts-zig"}) as s:
        needs(s, "github")
        no_offer(s)


def test_no_offer_after_the_input_ended(model):
    with begin(model, text("x", delay=0.5)) as s:
        s.user("go")
        needs(s, "github")
        offered(s)
        s.end()
        s.exit(0)
