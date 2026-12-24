"""Signing in: from a terminal, through the host and through the model."""

import json
import os
import signal
import subprocess
import tempfile
import time
import urllib.request

from harness import BINARY, Session, check, equal, text, tools
from mcp_stdio import begin, offered, settled, statuses
from oauth_server import SECRETS, OAuth, Place


def place_of(d, web, **more):
    return Place(d, {"w": {"url": web.url, **more}})


def follow(url):
    """What a browser does, up to the address where it ends."""

    class Stay(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *args):
            return None

    try:
        urllib.request.build_opener(Stay).open(url, timeout=5)
    except urllib.error.HTTPError as e:
        return e.headers["location"]
    raise AssertionError("no redirect")


def clean(s):
    told = json.dumps([f for f in s.frames if f["type"] != "control_response"]) + s.stderr()
    for x in SECRETS:
        check(x not in told, "a secret leaked: " + x)


# ---- the command ------------------------------------------------------------


def test_command(model):
    web = OAuth(["names=echo"])
    with tempfile.TemporaryDirectory() as d:
        place = place_of(d, web)
        equal(place.run(BINARY, "status")[1], "w (%s): not signed in\n" % web.origin)
        code, out, err = place.run(BINARY, "login", "w", "--scope", "extra")
        equal((code, out), (0, ""), err)
        check('Open this URL to authorize "w":' in err, err)
        equal(web.authorized[0]["scope"], "read extra")
        code, _, err = place.run(BINARY, "login", "w")
        equal((code, len(web.authorized)), (0, 1), err)
        check("Already signed in" in err, err)
        equal(place.run(BINARY, "status")[1], "w (%s): signed in\n" % web.origin)
        [s] = json.loads(place.run(BINARY, "status", "--json")[1])
        equal((s["signed_in"], s["refreshable"], s["granted_scope"]), (True, True, "read extra"))
        equal(oct(os.stat(place.tokens).st_mode & 0o777), "0o600")
        equal(os.listdir(os.path.join(place.config, "mcp-oauth-locks")), [])
        equal(place.run(BINARY, "logout", "w")[2], 'Signed out of "w".\n')
        equal(place.saved(), [])
        equal(place.run(BINARY, "logout", "w")[0], 0)
        equal(os.listdir(os.path.join(place.base, "home")), [])
        equal(sorted(os.listdir(place.config)), ["mcp-oauth-locks", "settings.json"])


def test_encrypted(model):
    """qodercli can keep credentials where this program cannot read them."""
    web = OAuth(["names=echo"])
    with tempfile.TemporaryDirectory() as d:
        place = place_of(d, web)
        for command in ("login", "logout"):
            code, _, err = place.run(BINARY, command, "w", env={"QODER_FORCE_ENCRYPTED_FILE_STORAGE": "true"})
            equal(code, 1, err)
            check("are encrypted" in err, err)
        equal((web.authorized, sorted(os.listdir(place.config))), ([], ["settings.json"]))


def test_command_errors(model):
    web = OAuth(["names=echo"])
    with tempfile.TemporaryDirectory() as d:
        place = Place(d, {"w": {"url": web.url}, "own": {"url": web.url, "headers": {"Authorization": "Bearer x"}}, "local": {"command": "/no/such"}})
        for args, want in {("login",): "the name of an MCP server is missing", ("login", "none"): 'unknown MCP server "none"', ("login", "local"): "does not support OAuth",
                           ("login", "own"): "static Authorization header", ("login", "w", "--no-browser"): "without a browser or a terminal", ("logout", "none"): 'unknown MCP server "none"',
                           ("status", "--what"): "unknown option"}.items():
            code, _, err = place.run(BINARY, *args)
            equal(code, 1, str(args))
            check(want in err, "%s: %s" % (args, err))
        code, _, err = place.run(BINARY, "login", "w", env={"SSH_CONNECTION": "x"})
        equal(code, 1, err)
        equal(web.seen, [])


def test_interrupted(model):
    web = OAuth(["names=echo"])
    for sig, code in ((signal.SIGINT, 130), (signal.SIGHUP, 129)):
        with tempfile.TemporaryDirectory() as d:
            place = place_of(d, web)
            with open(place.env["BROWSER"], "w") as f:
                f.write("#!/bin/sh\n")
            p = place.start(BINARY, "login", "w")
            while "Open this URL" not in p.stderr.readline():
                check(p.poll() is None, "it ended")
            time.sleep(0.2)
            p.send_signal(sig)
            equal(p.wait(5), code)
            equal(place.saved(), [])


def test_login_pty_close_and_nohup(model):
    """Closing the PTY ends `mcp login` with 129; nohup keeps SIGHUP ignored."""
    import fcntl
    import select
    import termios

    web = OAuth(["names=echo"])
    with tempfile.TemporaryDirectory() as d:
        place = place_of(d, web)
        master, slave = os.openpty()
        p = None
        try:
            def attach():
                os.setsid()
                fcntl.ioctl(slave, termios.TIOCSCTTY, 0)

            p = subprocess.Popen(
                [BINARY, "mcp", "login", "w", "--no-browser"],
                cwd=os.path.join(place.base, "ws"),
                env=place.env,
                stdin=slave,
                stdout=slave,
                stderr=slave,
                preexec_fn=attach,
            )
            os.close(slave)
            slave = -1
            buf = b""
            deadline = time.monotonic() + 5
            while b"Open this URL" not in buf and time.monotonic() < deadline:
                if not select.select([master], [], [], 0.1)[0]:
                    if p.poll() is not None:
                        break
                    continue
                try:
                    r = os.read(master, 4096)
                except OSError:
                    break
                if not r:
                    break
                buf += r
            check(b"Open this URL" in buf, "prompt did not appear")
            begin = time.monotonic()
            os.close(master)
            master = -1
            equal(p.wait(5), 129)
            check(time.monotonic() - begin < 5, "took too long after PTY close")
            equal(place.saved(), [])
        finally:
            if slave >= 0:
                os.close(slave)
            if master >= 0:
                os.close(master)
            if p is not None and p.poll() is None:
                p.kill()
                p.wait(5)

    with tempfile.TemporaryDirectory() as d:
        place = place_of(d, web)
        master, slave = os.openpty()
        p = None
        try:
            def ignore_hup():
                signal.signal(signal.SIGHUP, signal.SIG_IGN)

            p = subprocess.Popen(
                [BINARY, "mcp", "login", "w", "--no-browser"],
                cwd=os.path.join(place.base, "ws"),
                env=place.env,
                stdin=slave,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                preexec_fn=ignore_hup,
            )
            os.close(slave)
            slave = -1
            url = ""
            while not url:
                line = p.stderr.readline().strip()
                check(line or p.poll() is None, "it ended")
                url = line if line.startswith("http") else ""
            p.send_signal(signal.SIGHUP)
            time.sleep(0.2)
            check(p.poll() is None, "nohup mcp login exited on SIGHUP")
            os.write(master, follow(url).encode() + b"\n")
            err = p.communicate(timeout=15)[1]
            equal(p.returncode, 0, err)
            equal(len(place.saved()), 1)
        finally:
            if slave >= 0:
                os.close(slave)
            if master >= 0:
                os.close(master)
            if p is not None and p.poll() is None:
                p.kill()
                p.wait(5)


def test_pasted(model):
    """The browser runs on another machine."""
    web = OAuth(["names=echo"])
    with tempfile.TemporaryDirectory() as d:
        place = place_of(d, web)
        master, slave = os.openpty()
        p = place.start(BINARY, "login", "w", "--no-browser", stdin=slave)
        os.close(slave)
        url = ""
        while not url:
            line = p.stderr.readline().strip()
            check(line or p.poll() is None, "it ended")
            url = line if line.startswith("http") else ""
        os.write(master, b"http://localhost:1/oauth/callback?code=x&state=y\n")
        while "Try again" not in p.stderr.readline():
            check(p.poll() is None, "it ended")
        os.write(master, follow(url).encode() + b"\n")
        err = p.communicate(timeout=15)[1]
        os.close(master)
        equal(p.returncode, 0, err)
        equal(len(place.saved()), 1)


def test_pasted_in_vain(model):
    """A sign-in that is over does not ask for another address."""
    web = OAuth(["names=echo", "token-redirect=http://localhost:1/"])
    with tempfile.TemporaryDirectory() as d:
        place = place_of(d, web)
        master, slave = os.openpty()
        p = place.start(BINARY, "login", "w", "--no-browser", stdin=slave)
        os.close(slave)
        url = ""
        while not url:
            line = p.stderr.readline().strip()
            check(line or p.poll() is None, "it ended")
            url = line if line.startswith("http") else ""
        os.write(master, follow(url).encode() + b"\n")
        err = p.communicate(timeout=15)[1]
        os.close(master)
        equal(p.returncode, 1, err)
        check("Error: " in err and "Try again" not in err, err)


def test_not_saved(model):
    """A token that ends with the command is not a sign-in."""
    web = OAuth(["names=echo"])
    with tempfile.TemporaryDirectory() as d:
        place = place_of(d, web)
        os.chmod(place.config, 0o500)
        try:
            code, _, err = place.run(BINARY, "login", "w")
        finally:
            os.chmod(place.config, 0o700)
        equal((code, place.saved()), (1, []), err)
        check("could not be saved" in err and "available" not in err, err)


def test_redirect_port(model):
    web = OAuth(["names=echo"])
    with tempfile.TemporaryDirectory() as d:
        place = place_of(d, web, oauth={"redirectUri": "http://127.0.0.1:0/x"})
        import socket
        with socket.socket() as busy:
            busy.bind(("127.0.0.1", 0))
            busy.listen()
            port = busy.getsockname()[1]
            code, _, err = place.run(BINARY, "login", "w", env={"OAUTH_CALLBACK_PORT": str(port)})
            equal(code, 1, err)
            check("cannot listen on port %d" % port in err, err)


# ---- the host ---------------------------------------------------------------


def test_host(model):
    web = OAuth(["names=echo"])
    call = tools(("mcp__w__echo", {"text": "hi"}))
    with begin(model, {"w": {"url": web.url}, "local": {"command": "/no/such"}}, call, text("done")) as s:
        equal(statuses(s)["w"], "needs-auth")
        equal(s.error("mcp_authenticate", serverName="local"), 'MCP server "local" does not support OAuth')
        equal(s.error("mcp_authenticate", serverName="w", redirectUri="javascript:alert(1)"), "The redirect URI is not allowed")
        r = s.ok("mcp_authenticate", serverName="w", redirectUri="my-app://back")
        equal((r["requiresUserAction"], len(web.authorized)), (True, 0))
        equal(s.error("mcp_authenticate", serverName="w"), 'MCP OAuth flow already in progress for "w"')
        back = follow(r["authUrl"])
        check(back.startswith("my-app://back?"), back)
        check("state" in s.error("mcp_oauth_callback_url", serverName="w", callbackUrl="my-app://back?code=c&state=wrong"), "no reason")
        equal(s.error("mcp_oauth_callback_url", serverName="none", callbackUrl=back), 'no OAuth flow in progress for "none"')
        s.ok("mcp_oauth_callback_url", serverName="w", callbackUrl=back)
        equal(statuses(s)["w"], "connected")
        s.user("go")
        equal(s.tool_result()["content"], "hi")
        s.result()
        equal(s.ok("mcp_authenticate", serverName="w"), {"requiresUserAction": False})
        s.ok("mcp_clear_auth", serverName="w")
        equal(statuses(s)["w"], "needs-auth")
        clean(s)
        s.end()
        s.exit(0)


def test_host_offer(model):
    """The host is asked when a server wants a sign-in."""
    web = OAuth(["names=echo"])
    for answer in ("url", "code", "token"):
        with Session(model, [text("done")], settings={"mcpServers": {"w": {"url": web.url}}}) as s:
            s.init()
            q = s.incoming_request("mcp_oauth_required")
            equal(q["request"]["server_name"], "w")
            equal(q["request"]["scopes"], ["read"])
            back = follow(q["request"]["auth_url"])
            value = {"url": {"callbackUrl": back}, "code": {"code": back.split("code=")[1].split("&")[0]}, "token": {"token": {"accessToken": web.issue("read")["access_token"]}}}[answer]
            s.reply(q, value)
            settled(s, "w", "connected")
            clean(s)


def test_injected(model):
    web = OAuth(["names=echo"])
    with begin(model, {"w": {"url": web.url}}) as s:
        equal(s.error("mcp_inject_token", serverName="none", token={"accessToken": "x"}), 'unknown MCP server "none"')
        s.ok("mcp_inject_token", serverName="w", token={"accessToken": web.issue("read")["access_token"]})
        equal(statuses(s)["w"], "connected")
        # The token is kept although the server does not take it.
        s.ok("mcp_inject_token", serverName="w", token={"accessToken": "no-good"})
        equal(statuses(s)["w"], "needs-auth")
        clean(s)


def test_session_ends(model):
    web = OAuth(["names=echo"])
    with begin(model, {"w": {"url": web.url}}) as s:
        s.ok("mcp_authenticate", serverName="w")
        s.end()
        s.exit(0, 6)


# ---- the model --------------------------------------------------------------


def test_model(model):
    web = OAuth(["names=echo"])
    script = [tools(("mcp__w__authenticate", {})), text("please open it"), tools(("mcp__w__echo", {"text": "hi"})), text("done")]
    with begin(model, {"w": {"url": web.url}}, *script) as s:
        s.user("go")
        r = s.tool_result()["content"]
        url = next(x for x in r.split() if x.startswith("http"))
        s.result()
        check("mcp__w__authenticate" in offered(s), "the tool is missing")
        subprocess.run(["curl", "-sSL", url], check=True, capture_output=True, timeout=10)
        settled(s, "w", "connected")
        s.user("more")
        equal(s.tool_result()["content"], "hi")
        s.result()
        names = offered(s, 2)
        check("mcp__w__echo" in names and "mcp__w__authenticate" not in names, str(names))
        clean(s)


def test_nobody_there(model):
    """One prompt, no host: says what to run and goes on."""
    web = OAuth(["names=echo"])
    s = Session(model, [tools(("mcp__w__authenticate", {})), text("done")], sdk=False, text_prompt="go", args=("--yolo",),
                settings={"mcp": {"lazyLoad": False}, "mcpServers": {"w": {"url": web.url}}})
    with s:
        r = s.tool_result()
        equal((r["is_error"], "zoder mcp login w" in r["content"]), (True, True))
        s.result()
        s.exit(0)
        check('[mcp] "w" requires authentication; run: zoder mcp login w' in s.stderr(), s.stderr())
        equal(web.registered, [])


def test_missing_rights(model):
    """Asked for once, and granted by the next sign-in."""
    web = OAuth(["names=echo,scope"])
    with tempfile.TemporaryDirectory() as d:
        place = place_of(d, web)
        equal(place.run(BINARY, "login", "w")[0], 0)
        script = [tools(("mcp__w__scope", {})), tools(("mcp__w__scope", {})), tools(("mcp__w__echo", {"text": "hi"})), text("done")]
        with begin(model, {"w": {"url": web.url}}, *script, config=place.config) as s:
            s.user("go")
            for _ in range(2):
                check("needs additional permissions: admin" in s.tool_result()["content"], "the reason is missing")
            equal(s.tool_result()["content"], "hi")
            s.result()
            s.end()
            s.exit(0)
        equal(place.saved()[0]["_zoder"]["pendingScope"], "read admin")
        check("needs more permissions" in place.run(BINARY, "status")[1], "not in the status")
        equal(place.run(BINARY, "login", "w")[0], 0)
        equal(web.authorized[1]["scope"], "read admin")
        equal((place.saved()[0]["token"]["scope"], place.saved()[0].get("_zoder")), ("read admin", None))
