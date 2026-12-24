"""The host chooses the model of each request."""

import json
import time

from harness import Session, check, equal, text, tools


def begin(model, *script, **more):
    s = Session(model, list(script), **more)
    s.init(modelPolicyProvider=True)
    s.user("go")
    return s


def ask(s):
    return s.incoming_request("get_model_policy")


def test_question(model):
    echo = tools(("StubEcho", {"text": "x"}))
    with begin(model, echo, text("done")) as s:
        q = ask(s)
        body = q["request"]
        equal((body["purpose"], body["turnIndex"], body["resolvedModel"]), ("main", 0, "p/m1"))
        equal([m["value"] for m in body["models"]], ["p/m1", "p/m2"])
        check("agentId" not in body and "test-key-1" not in json.dumps(body), "extra fields")
        s.reply(q, {"type": "get_model_policy"})
        q = ask(s)
        equal(q["request"]["turnIndex"], 1)
        s.reply(q, {"type": "get_model_policy", "model": "p/m2"})
        s.result()
        equal([r["body"]["model"] for r in s.requests()], ["m1", "m2"])


def test_never_asked_without_consent(model):
    with Session(model, [text("done")]) as s:
        s.init(modelPolicyProvider=False)
        s.user("go")
        s.result()
        check("get_model_policy" not in json.dumps(s.frames), "asked")


def failing(model, answer, message, code=None):
    with begin(model, text("never")) as s:
        answer(s, ask(s))
        r = s.result(13)
        equal(r["errors"], [message])
        equal(r.get("error_code"), code)
        equal(s.requests(), [])
        check("secret-key" not in json.dumps(s.frames) + s.stderr(), "a key leaked")
        s.end()
        s.exit(1)


def custom(**fields):
    return {"type": "get_model_policy", "model": "x", "custom_model": fields}


def test_failures(model):
    failing(model, lambda s, q: s.refuse(q, "no budget, key test-key-1", code="budget"), "no budget, key [redacted]", "budget")
    failing(model, lambda s, q: s.reply(q, {"model": "p/none"}), 'Model "p/none" is not available.')
    failing(model, lambda s, q: s.reply(q, {"model": 7}), "The model policy response is not valid.")
    failing(model, lambda s, q: s.reply(q, custom(api_key="secret-key", provider="deepseek")), 'custom_model for provider "deepseek" requires url')
    failing(model, lambda s, q: s.reply(q, custom(api_key="secret-key", url="http://h", style="zzz")), "Unsupported custom_model style: zzz")
    failing(model, lambda s, q: s.reply(q, custom(api_key="secret-key", url="ftp://h")), "The url of custom_model must be an http(s) URL without credentials, query, or fragment")


def test_timeout(model):
    begin_at = time.monotonic()
    failing(model, lambda s, q: s.cancel_of(q, 12), "The model policy request timed out.")
    check(9 < time.monotonic() - begin_at < 13, "wrong time limit")


def test_input_ends(model):
    failing(model, lambda s, q: s.end() or setattr(s, "end", lambda: None), "The SDK host is gone, so it cannot choose a model.")


def test_custom_model(model):
    with begin(model, text("one"), text("two")) as s:
        url = "http://127.0.0.1:%d/%s/v1" % (model.port, s.key)
        s.reply(ask(s), custom(api_key="secret-key", url=url, provider="other", style="openai"))
        equal(s.result()["result"], "one")
        equal((s.requests()[0]["body"]["model"], s.requests()[0]["auth"]), ("x", "Bearer secret-key"))
        s.user("again")
        s.reply(ask(s))  # back to the configured provider
        equal(s.result()["result"], "two")
        equal((s.requests()[1]["body"]["model"], s.requests()[1]["auth"]), ("m1", "Bearer test-key-1"))
        s.end()
        s.exit(0)
        transcripts = "".join(open(p, errors="replace").read() for p in files(s.base + "/config"))
        check("again" in transcripts, "there is no transcript")
        check("secret-key" not in transcripts + json.dumps(s.frames) + s.stderr(), "the key was kept")


def files(root):
    import os
    return [os.path.join(d, f) for d, _, names in os.walk(root) for f in names]


def test_host_supplies_the_only_model(model):
    with Session(model, [text("one")], args=["--model", "nowhere/none"], model_flag=False) as s:
        s.init(modelPolicyProvider=True)
        s.user("go")
        q = ask(s)
        check("resolvedModel" not in q["request"], "a model was resolved")
        s.reply(q, {"model": "p/m2"})
        equal(s.result()["result"], "one")
        s.user("go")
        s.reply(ask(s))
        equal(s.result()["errors"], ['Model "nowhere/none" is not available.'])


def test_interrupt(model):
    with begin(model, text("two")) as s:
        q = ask(s)
        s.ask("interrupt")
        s.cancel_of(q)
        equal(s.result()["errors"], ["Operation aborted"])
        s.user("again")
        s.reply(ask(s))
        equal(s.result()["result"], "two")
