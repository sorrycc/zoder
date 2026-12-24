"""Finding the authorization server, and what is refused on the way there."""

import tempfile

import server
from harness import BINARY, check, equal
from oauth_server import OAuth, Place


def login(words=(), oauth=None, code=0, args=()):
    """Signs in to a new server; returns it, the place and stderr."""
    web = OAuth(["names=echo", *words])
    with tempfile.TemporaryDirectory() as d:
        place = Place(d, {"w": {"url": web.url, **({"oauth": oauth} if oauth else {})}})
        got, _, err = place.run(BINARY, "login", "w", *args)
        equal(got, code, err)
        saved = place.saved()
    if code:
        equal(saved, [])
    return web, saved[0] if saved else None, err


def test_everything_by_itself(model):
    web, saved, err = login()
    equal([web.registered[0][k] for k in ("token_endpoint_auth_method", "grant_types", "response_types")], ["none", ["authorization_code", "refresh_token"], ["code"]])
    equal(web.authorized[0]["scope"], "read")  # of the challenge, not all there are
    equal(saved["issuer"], web.origin)
    equal((saved["clientId"], saved.get("_zoder"), saved["resource"]), ("client-1", None, web.url))
    check('Signed in to "w"; 1 tool is available.' in err, err)


def test_without_metadata(model):
    login(["no-metadata"])
    login(["no-resource"])


def test_missing_pkce_field(model):
    _, _, err = login(["no-pkce-field"])
    check("does not say whether it supports PKCE" in err, err)


def test_refusals(model):
    for word, why in {"wrong-issuer": "another issuer", "other-resource": "", "metadata-redirect": "169.254.169.254 is not allowed", "no-registration": "", "plain-pkce": "PKCE"}.items():
        web, _, err = login([word], code=1)
        check('Error: Cannot sign in to MCP server "w": ' in err and why in err, word + ": " + err)
        equal((web.authorized, web.grants), ([], []), word)


def test_known_client(model):
    web, saved, _ = login(["no-registration"], {"clientId": "known", "scopes": ["a", "b"], "audiences": ["x"]})
    equal((web.authorized[0]["scope"], web.authorized[0]["audience"], saved["clientId"]), ("a b", "x", "known"))
    web, saved, _ = login(["no-registration"], {"clientId": "secretive", "clientSecret": "s3cret-client"})
    equal((web.grants[0]["client_secret"], saved["_zoder"]["authMethod"]), ("s3cret-client", "post"))


def test_known_endpoints(model):
    """Nothing to find out, but the server still says which rights it wants."""
    for scopes, want in ((None, "read"), (["a"], "a")):
        web = OAuth(["names=echo"])
        with tempfile.TemporaryDirectory() as d:
            oauth = {"clientId": "known", "authorizationUrl": web.origin + "/authorize", "tokenUrl": web.origin + "/token", **({"scopes": scopes} if scopes else {})}
            code, _, err = Place(d, {"w": {"url": web.url, "oauth": oauth}}).run(BINARY, "login", "w")
            equal(code, 0, err)
        equal(web.authorized[0].get("scope"), want)


def test_basic(model):
    web, saved, _ = login(["basic-only"])
    check("client_secret" not in web.grants[0], "the secret is in the body")
    equal(saved["_zoder"]["authMethod"], "basic")


def test_token_endpoint_redirects(model):
    """The code goes nowhere else."""
    other = server.Web()
    web, _, err = login(["token-redirect=" + other.origin + "/token"], code=1)
    equal((len(web.grants), other.seen), (1, []))
    check("redirects, which is not allowed here" in err, err)


def test_answers(model):
    login(["names-issuer"])
    _, _, err = login(["names-issuer", "other-issuer"], code=1)
    check("another authorization server" in err, err)
    _, _, err = login(["deny"], code=1)
    check("The authorization was not granted (access_denied)" in err, err)
    web, _, _ = login(["wrong-state"])
    equal(len(web.grants), 1)
