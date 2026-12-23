"""Tokens that expire, get refused or are replaced by another process."""

import tempfile
import time

from harness import BINARY, check, equal, text, tools
from mcp_stdio import begin, settled, statuses
from oauth_server import OAuth, Place

ECHO = tools(("mcp__w__echo", {"text": "hi"}))


class signed_in:
    """A server, and a place with a credential for it."""

    def __init__(self, *words):
        self.words = words

    def __enter__(self):
        self.folder = tempfile.TemporaryDirectory()
        self.web = OAuth(["names=echo", *self.words])
        self.place = Place(self.folder.name, {"w": {"url": self.web.url}})
        code, _, err = self.place.run(BINARY, "login", "w")
        equal(code, 0, err)
        return self

    def __exit__(self, *args):
        self.folder.cleanup()

    def session(self, model, *script):
        return begin(model, {"w": {"url": self.web.url}}, *script, env={"QODERCLI_ZIG_HOME": self.place.state})

    def expire(self, revoke=True):
        """What was issued so far does not work any more."""
        if revoke:
            self.web.tokens.clear()
        self.place.change(expires_at=int(time.time() * 1000) - 1000)


def test_stored(model):
    """A new session needs no sign-in, and no refresh."""
    with signed_in() as x, x.session(model, ECHO, text("done")) as s:
        s.user("go")
        equal(s.tool_result()["content"], "hi")
        s.result()
        equal(len(x.web.grants), 1)


def test_expired(model):
    with signed_in("rotate") as x:
        x.expire()
        with x.session(model, ECHO, text("done")) as s:
            equal(statuses(s), {"w": "connected"})
            s.user("go")
            equal(s.tool_result()["content"], "hi")
            s.result()
        equal(len(x.web.refreshed()), 1)
        equal(x.place.saved()[0]["refresh_token"], "r3fresh-2")


def test_short_lived(model):
    """Refreshed again and again while calls go on."""
    with signed_in("rotate", "expires=2") as x:
        script = [tools(("mcp__w__echo", {"text": str(i)}), delay=0.7) for i in range(6)]
        with x.session(model, *script, text("done")) as s:
            s.user("go")
            equal([s.tool_result()["content"] for _ in range(6)], [str(i) for i in range(6)])
            s.result()
        equal(x.web.problems, [])
        check(len(x.web.refreshed()) >= 2, "too few refreshes")


def test_refused(model):
    """The server forgot the token before its time: a new one, and the call again."""
    with signed_in("rotate") as x, x.session(model, ECHO, text("done")) as s:
        equal(statuses(s), {"w": "connected"})
        x.web.tokens.clear()
        s.user("go")
        equal(s.tool_result()["content"], "hi")
        s.result()
        equal((len(x.web.refreshed()), x.web.problems), (1, []))


def test_no_use(model):
    """The refresh token is dead: the credential goes, and the person is needed."""
    with signed_in("invalid-grant") as x, x.session(model, ECHO, text("done")) as s:
        equal(statuses(s), {"w": "connected"})
        x.web.tokens.clear()
        s.user("go")
        r = s.tool_result()
        equal(r["is_error"], True)
        check("mcp login w" in r["content"], r["content"])
        s.result()
        settled(s, "w", "needs-auth")
        equal(x.place.saved(), [])


def test_lost_answer(model):
    """Not sent again: the server may have replaced the token already."""
    for word in ("drop", "busy"):
        with signed_in(word) as x:
            x.expire()
            with x.session(model, text("done")) as s:
                check(statuses(s)["w"] in ("failed", "pending"), str(statuses(s)))
                equal(len(x.web.refreshed()), 1, word)
            equal(len(x.place.saved()), 1, word)


def test_still_good(model):
    """A refresh that fails early leaves the old token in use."""
    with signed_in("busy") as x:
        x.place.change(expires_at=int(time.time() * 1000) + 60_000)
        with x.session(model, ECHO, text("done")) as s:
            s.user("go")
            equal(s.tool_result()["content"], "hi")
            s.result()


def test_two_processes(model):
    """Both need a new token at the same time; the refresh token works once."""
    for _ in range(3):
        with signed_in("rotate", "slow-token=0.3") as x:
            x.expire()
            sessions = [x.session(model, ECHO, text("done")) for _ in range(3)]
            try:
                for s in sessions:
                    s.user("go")
                for s in sessions:
                    equal(s.tool_result()["content"], "hi")
                    s.result()
            finally:
                for s in sessions:
                    s.__exit__(None, None, None)
            equal((len(x.web.refreshed()), x.web.problems), (1, []))


def test_other_client(model):
    """Someone signed in anew meanwhile: the old secret is not sent."""
    with signed_in("rotate") as x, x.session(model, ECHO, text("done")) as s:
        equal(statuses(s), {"w": "connected"})
        x.web.tokens.clear()
        equal(x.place.run(BINARY, "login", "w")[0], 0)
        before = len(x.web.grants)
        s.user("go")
        equal(s.tool_result()["content"], "hi")
        equal(len(x.web.grants), before)


def test_never_taken(model):
    """Tokens that are fresh and refused do not lead to a loop."""
    with tempfile.TemporaryDirectory() as d:
        web = OAuth(["names=echo", "refuse-tokens"])
        place = Place(d, {"w": {"url": web.url}})
        code, _, err = place.run(BINARY, "login", "w")
        equal(code, 1)
        check('Signed in to "w", but the server cannot be used' in err, err)
        check(len(web.grants) <= 2, "too many requests for tokens")


def test_sign_in_again(model):
    """The stored credential turns out to be dead during the sign-in itself."""
    for expired in (True, False):
        with signed_in("invalid-grant") as x:
            x.web.tokens.clear()
            if expired:
                x.expire()
            code, _, err = x.place.run(BINARY, "login", "w")
            equal(code, 0, err)
            equal((len(x.web.authorized), x.place.saved()[0]["access_token"]), (2, "acc3ss-2"))


def test_sign_in_after_refresh(model):
    """The server refuses the stored token and the one that replaces it."""
    with signed_in("rotate") as x:
        x.web.on["refuse-tokens"] = ""
        code, _, err = x.place.run(BINARY, "login", "w")
        equal((code, len(x.web.authorized)), (1, 2), err)
        check('Signed in to "w", but the server cannot be used' in err, err)


def test_nobody_to_ask(model):
    """The stored credential is dead and there is nobody who could sign in."""
    with signed_in("invalid-grant") as x:
        x.expire()
        started = time.monotonic()
        code, _, err = x.place.run(BINARY, "login", "w", "--no-browser")
        equal(code, 1, err)
        check("without a browser or a terminal" in err and "Open this URL" not in err, err)
        check(time.monotonic() - started < 15, "it waited")
