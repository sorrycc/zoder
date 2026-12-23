"""A fake MCP server over HTTP that is its own authorization server.

    OAuth(words) -> Web

Words, besides those of `server.py`:

    no-metadata         only the endpoints of the first version of the protocol
    no-resource         no metadata about the resource, only about itself
    wrong-issuer        its metadata are about another issuer
    other-resource      the resource has another origin
    metadata-redirect   metadata redirect to an address inside a cloud
    no-registration     clients must be known beforehand
    basic-only          the secret of a client goes into a header
    no-pkce-field       does not say whether it supports PKCE
    plain-pkce          supports only the weak form
    wrong-state         something else calls back first
    deny                the person says no
    names-issuer        answers say who sends them
    other-issuer        and lie about it
    expires=<seconds>   of access tokens, 3600 by default
    rotate              a refresh token works once
    invalid-grant       refresh tokens never work
    drop                a refresh is carried out, but the answer gets lost
    busy                a refresh gets 503
    slow-token=<s>      the token endpoint takes its time
    token-redirect=<u>  the token endpoint redirects
    refuse-tokens       issues tokens that the server does not take
"""

import base64
import hashlib
import json
import os
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request

import server

SCRIPT = """#!/bin/sh
printf '%%s\\n' "$1" >> '%s'
exec curl -sSL -o '%s' "$1"
"""


class OAuth(server.Web):
    def __init__(self, words=()):
        self.lock = threading.Lock()
        self.clients = {"known": "", "secretive": "s3cret-client"}
        self.codes = {}
        self.tokens = {}
        self.refreshes = {}
        self.used = set()
        self.counter = 0
        self.grants = []
        self.registered = []
        self.authorized = []
        self.problems = []
        super().__init__(words, self.route)
        self.on = self.fake.on

    # ---- the resource ----

    def allowed(self, h):
        t = self.tokens.get(h.headers.get("authorization", "").removeprefix("Bearer "))
        if t and t["until"] > time.time() and "refuse-tokens" not in self.on:
            return True
        self.reply(h, 401, {"error": "unauthorized"}, www_authenticate=self.challenge(h))
        return False

    def challenge(self, h):
        if "no-metadata" in self.on or "no-resource" in self.on:
            return "Bearer"
        return 'Bearer resource_metadata="%s/meta", scope="read"' % self.origin

    def scope_of(self, h):
        t = self.tokens.get(h.headers.get("authorization", "").removeprefix("Bearer "))
        return t["scope"].split() if t else []

    # ---- the authorization server ----

    def route(self, h, body):
        """True when this answered the request."""
        path, _, query = h.path.partition("?")
        if body is not None and body.get("method") == "tools/call" and body["params"]["name"] == "scope":
            if self.allowed(h):
                if "admin" in self.scope_of(h):
                    self.reply(h, 200, {"jsonrpc": "2.0", "id": body["id"], "result": {"content": [{"type": "text", "text": "allowed"}]}})
                else:
                    self.reply(h, 403, b"", www_authenticate='Bearer error="insufficient_scope", scope="admin"')
            return True
        if path == "/mcp":
            return False
        if path == "/meta" or path.startswith("/.well-known/oauth-protected-resource"):
            if "no-metadata" in self.on or "no-resource" in self.on:
                return self.reply(h, 404) or True
            if "metadata-redirect" in self.on:
                return self.reply(h, 302, location="http://169.254.169.254/latest/meta-data") or True
            resource = "http://localhost:1/mcp" if "other-resource" in self.on else self.url
            return self.reply(h, 200, {"resource": resource, "authorization_servers": [self.origin], "scopes_supported": ["read", "write"]}) or True
        if path.startswith("/.well-known/"):
            if "no-metadata" in self.on or path != "/.well-known/oauth-authorization-server":
                return self.reply(h, 404) or True
            return self.reply(h, 200, self.metadata()) or True
        if path == "/authorize":
            return self.authorize(h, dict(urllib.parse.parse_qsl(query))) or True
        return self.reply(h, 404) or True

    def metadata(self):
        m = {"issuer": self.origin + ("/other" if "wrong-issuer" in self.on else ""), "authorization_endpoint": self.origin + "/authorize",
             "token_endpoint": self.origin + "/token", "code_challenge_methods_supported": ["plain"] if "plain-pkce" in self.on else ["plain", "S256"],
             "scopes_supported": ["never", "asked"]}
        if "no-registration" not in self.on:
            m["registration_endpoint"] = self.origin + "/register"
        if "no-pkce-field" in self.on:
            del m["code_challenge_methods_supported"]
        if "basic-only" in self.on:
            m["token_endpoint_auth_methods_supported"] = ["client_secret_basic"]
        if "names-issuer" in self.on:
            m["authorization_response_iss_parameter_supported"] = True
        return m

    def post(self, h):
        path = h.path.partition("?")[0]
        if path not in ("/register", "/token"):
            return super().post(h)
        raw = h.rfile.read(int(h.headers.get("content-length", 0)))
        if path == "/register":
            return self.register(h, json.loads(raw))
        return self.token_request(h, dict(urllib.parse.parse_qsl(raw.decode())))

    def register(self, h, m):
        if "no-registration" in self.on:
            return self.reply(h, 404)
        self.registered.append(m)
        out = {**m, "client_id": "client-%d" % len(self.registered)}
        if "basic-only" in self.on:
            out["client_secret"] = "s3cret: %d" % len(self.registered)
        self.clients[out["client_id"]] = out.get("client_secret", "")
        self.reply(h, 201, out)

    def authorize(self, h, q):
        self.authorized.append(q)
        if q.get("client_id") not in self.clients or q.get("code_challenge_method") != "S256" or q.get("resource") != self.url:
            self.problems.append(q)
            return self.reply(h, 400, b"bad request", "text/plain")
        answer = {"state": q["state"]}
        if "deny" in self.on:
            answer["error"] = "access_denied"
        else:
            answer["code"] = "c0de-%d" % len(self.authorized)
            self.codes[answer["code"]] = q
        if "names-issuer" in self.on:
            answer["iss"] = self.origin + ("/liar" if "other-issuer" in self.on else "")
        if "wrong-state" in self.on:
            wrong = urllib.parse.urlencode({"code": "c0de-of-someone", "state": "wrong"})
            try:
                urllib.request.urlopen(q["redirect_uri"] + "?" + wrong, timeout=5).read()
            except urllib.error.HTTPError as e:
                e.read()
        self.reply(h, 302, location=q["redirect_uri"] + "?" + urllib.parse.urlencode(answer))

    def refuse(self, h, code, status=400):
        self.reply(h, status, {"error": code, "error_description": "s3cret-description"})

    def token_request(self, h, q):
        self.grants.append(q)
        if "token-redirect" in self.on:
            return self.reply(h, 307, location=self.on["token-redirect"])
        time.sleep(float(self.on.get("slow-token", 0)))
        client, secret = q.get("client_id"), q.get("client_secret", "")
        basic = h.headers.get("authorization", "")
        if basic.startswith("Basic "):
            client, secret = [urllib.parse.unquote_plus(x) for x in base64.b64decode(basic[6:]).decode().split(":", 1)]
        elif "basic-only" in self.on:
            return self.refuse(h, "invalid_client", 401)
        if client not in self.clients or self.clients[client] != secret:
            return self.refuse(h, "invalid_client", 401)
        if q.get("resource") != self.url:
            return self.refuse(h, "invalid_target")
        if q["grant_type"] == "authorization_code":
            start = self.codes.pop(q.get("code"), None)
            digest = hashlib.sha256(q.get("code_verifier", "").encode()).digest()
            if not start or start["redirect_uri"] != q.get("redirect_uri") or base64.urlsafe_b64encode(digest).rstrip(b"=").decode() != start["code_challenge"]:
                return self.refuse(h, "invalid_grant")
            return self.reply(h, 200, self.issue(start.get("scope", "")))
        old = q.get("refresh_token")
        if "busy" in self.on:
            return self.reply(h, 503)
        with self.lock:
            if "invalid-grant" in self.on or old not in self.refreshes or old in self.used:
                self.problems.append(old)
                return self.refuse(h, "invalid_grant")
            if "rotate" in self.on:
                self.used.add(old)
            out = self.issue(self.refreshes[old], None if "rotate" in self.on else old)
        if "drop" in self.on:
            h.close_connection = True
            return None
        self.reply(h, 200, out)

    def issue(self, scope, refresh=None):
        self.counter += 1
        access, refresh = "acc3ss-%d" % self.counter, refresh or "r3fresh-%d" % self.counter
        seconds = float(self.on.get("expires", 3600))
        self.tokens[access] = {"until": time.time() + seconds, "scope": scope}
        self.refreshes[refresh] = scope
        return {"access_token": access, "token_type": "bearer", "expires_in": seconds, "refresh_token": refresh, "scope": scope}

    def refreshed(self):
        return [g for g in self.grants if g["grant_type"] == "refresh_token"]


SECRETS = ("acc3ss-", "r3fresh-", "c0de-", "s3cret")


# ---- the command ------------------------------------------------------------


def browser(directory):
    """A program that does what the person would do. Returns its path."""
    path = os.path.join(directory, "browser")
    with open(path, "w") as f:
        f.write(SCRIPT % (os.path.join(directory, "opened"), os.path.join(directory, "page")))
    os.chmod(path, 0o755)
    return path


class Place:
    """Directories that several runs share."""

    def __init__(self, directory, servers):
        self.base = os.path.realpath(directory)
        self.state = os.path.join(self.base, "state")
        for name in ("home", "config", "state", "ws"):
            os.makedirs(os.path.join(self.base, name), exist_ok=True)
        with open(os.path.join(self.base, "config/settings.json"), "w") as f:
            json.dump({"mcpServers": servers}, f)
        self.env = {"PATH": os.environ["PATH"], "HOME": os.path.join(self.base, "home"), "TMPDIR": self.base,
                    "QODER_CONFIG_DIR": os.path.join(self.base, "config"), "QODERCLI_ZIG_HOME": self.state, "BROWSER": browser(self.base)}

    def start(self, binary, *args, env=None, **more):
        return subprocess.Popen([binary, "mcp", *args], cwd=os.path.join(self.base, "ws"), env={**self.env, **(env or {})},
                                stdin=more.pop("stdin", subprocess.DEVNULL), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, **more)

    def run(self, binary, *args, **more):
        """(exit code, stdout, stderr)"""
        p = self.start(binary, *args, **more)
        out, err = p.communicate(timeout=30)
        for s in SECRETS:
            assert s not in out + err, "a secret was printed: " + out + err
        return p.returncode, out, err

    def saved(self):
        d = os.path.join(self.state, "mcp-oauth")
        names = [n for n in os.listdir(d) if n.endswith(".json")] if os.path.isdir(d) else []
        return [json.load(open(os.path.join(d, n))) for n in sorted(names)]

    def change(self, **fields):
        """Changes the only credential."""
        d = os.path.join(self.state, "mcp-oauth")
        [name] = [n for n in os.listdir(d) if n.endswith(".json")]
        path = os.path.join(d, name)
        value = {**json.load(open(path)), **fields}
        with open(path, "w") as f:
            json.dump(value, f)


if __name__ == "__main__":
    sys.exit("for tests only")
