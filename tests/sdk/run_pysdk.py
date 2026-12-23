"""See run-pysdk.sh. `expected.json` says which tests must pass."""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ElementTree

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from harness import BINARY, ROOT, FakeModel, text, tools  # noqa: E402

GROUPS = 4
LIMIT = 170


# ---- a model that does what the prompt says ---------------------------------


def content(message):
    value = message.get("content") or ""
    return value if isinstance(value, str) else value[-1].get("text", "") if value else ""


def obedient(body, number):
    """Calls the tool the prompt describes, then says it is done. `STEPS` and a
    JSON array says it exactly: calls `[[name, input], ...]` or a text, one
    after the other. Agents can get such a prompt from another one."""
    messages = body["messages"]
    at = max(i for i, m in enumerate(messages) if m["role"] == "user")
    prompt = content(messages[at])
    if prompt.startswith("STEPS "):
        steps = json.loads(prompt[6:])
        step = steps[min(sum(m["role"] == "assistant" for m in messages[at:]), len(steps) - 1)]
        return text(step) if isinstance(step, str) else tools(*step)
    if prompt == "SYSTEM":
        return text(json.dumps(messages[0]["content"]))
    done = sum(m["role"] == "tool" for m in messages[at:])
    squeezed = re.sub(r"\W", "", prompt.lower())
    for offered in body.get("tools", []):
        name = offered["function"]["name"]
        words = name.split("__")[-1].lower().split("_")
        if not name.startswith("mcp__") or not all(w in squeezed for w in words):
            continue
        wanted = 2 if re.search(r"\btwice\b", prompt) else 1
        if done < wanted:
            return tools((name, arguments(offered["function"]["parameters"], prompt)))
        break
    return text("ok")


def arguments(schema, prompt):
    quoted = re.findall(r"\"([^\"]*)\"|'([^']*)'", prompt)
    first = next((a or b for a, b in quoted), "x")
    out = {}
    for name, sub in schema.get("properties", {}).items():
        found = re.search(r"\b%s\b[^\"']{0,40}[\"']([^\"']*)[\"']" % re.escape(name), prompt)
        if found:
            out[name] = found.group(1)
        elif name in schema.get("required", []):
            out[name] = first if sub.get("type", "string") == "string" else 1
    return out


# ---- the SDK ----------------------------------------------------------------


def run(*command, **more):
    return subprocess.run(command, check=True, **more)


def prepare(version):
    """Copies the SDK out of its repository and installs what it needs."""
    source = os.environ.get("PYSDK_DIR", os.path.expanduser("~/Projects/qoder-agent-sdk-python"))
    commit = run("git", "-C", source, "rev-parse", version + "^{commit}", capture_output=True, text=True).stdout.strip()
    base = os.path.join(ROOT, ".zig-cache/pysdk", commit[:12])
    ready = os.path.join(base, "ready")
    if os.path.exists(ready):
        return base
    shutil.rmtree(base, ignore_errors=True)
    os.makedirs(os.path.join(base, "sdk"))
    archive = subprocess.Popen(["git", "-C", source, "archive", commit], stdout=subprocess.PIPE)
    run("tar", "x", "-C", os.path.join(base, "sdk"), stdin=archive.stdout)
    if archive.wait() != 0:
        sys.exit("cannot copy the SDK")
    python = os.path.join(base, "venv/bin/python")
    packages = ["-e", os.path.join(base, "sdk"), "pytest", "pytest-asyncio", "pytest-timeout", "anyio[trio]", "python-dotenv"]
    if shutil.which("uv"):
        run("uv", "venv", "-q", os.path.join(base, "venv"))
        run("uv", "pip", "install", "-q", "-p", python, *packages)
    else:
        run(sys.executable, "-m", "venv", os.path.join(base, "venv"))
        run(python, "-m", "pip", "install", "-q", *packages)
    with open(ready, "w"):
        pass
    return base


def fixture(model):
    """A configuration directory and the program the SDK starts."""
    base = os.path.realpath(tempfile.mkdtemp(prefix="qz-pysdk-"))
    for name in ("config", "state"):
        os.mkdir(os.path.join(base, name))
    provider = {"baseUrl": "http://127.0.0.1:%d/sdk/v1" % model.port, "apiKey": "test-key", "models": [{"model": "m1"}]}
    with open(os.path.join(base, "config/settings.json"), "w") as f:
        json.dump({"providers": {"p": provider}, "model": {"name": "p/m1"}}, f)
    wrapper = os.path.join(base, "qodercli")
    # Some tests pass a minimal environment, so the values are written out.
    with open(wrapper, "w") as f:
        f.write("#!/bin/sh\nexport QODER_CONFIG_DIR='%s/config'\nexport QODERCLI_ZIG_HOME='%s/state'\nexec '%s' \"$@\"\n" % (base, base, BINARY))
    os.chmod(wrapper, 0o755)
    return base, wrapper


def results(path):
    """(test id, passed | failed | skipped, message) of a JUnit report."""
    if not os.path.exists(path):
        return
    for case in ElementTree.parse(path).iter("testcase"):
        name = case.get("classname").replace(".", "/") + "::" + case.get("name")
        problem = next((case.find(k) for k in ("failure", "error") if case.find(k) is not None), None)
        skipped = case.find("skipped")
        if problem is not None:
            yield name, "failed", (problem.get("message") or "") + "\n" + (problem.text or "")[-1500:]
        elif skipped is not None:
            yield name, "skipped", skipped.get("message") or ""
        else:
            yield name, "passed", ""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("version")
    parser.add_argument("--transport", choices=["zig"])
    parser.add_argument("-k", dest="filter")
    options = parser.parse_args()
    if not os.path.exists(BINARY):
        sys.exit("%s is missing; run `zig build` first" % BINARY)
    with open(os.path.join(ROOT, "tests/sdk/expected.json")) as f:
        expected = json.load(f)
    base = prepare(options.version)
    sdk = os.path.join(base, "sdk")
    files = [f for f in expected["must_pass"] if os.path.exists(os.path.join(sdk, f.split("::")[0]))]
    either = expected["either"]

    model = FakeModel()
    model.register("sdk", obedient)
    # Reachable only when the host supplies the model.
    model.register("custom", lambda body, number: text("custom %s %s" % (body["model"], model.requests["custom"][-1]["auth"])))
    place, wrapper = fixture(model)
    env = {"PATH": os.environ["PATH"], "HOME": place, "TMPDIR": place, "QODERCLI_PATH": wrapper, "QODER_PERSONAL_ACCESS_TOKEN": "dummy", "QODER_PAT": "dummy",
           "QZ_SETTINGS": os.path.join(place, "config/settings.json"), "PYTHONPATH": os.pathsep.join([os.path.join(ROOT, "tests/sdk"), os.path.join(ROOT, "adapters/python"), sdk])}
    command = [os.path.join(base, "venv/bin/python"), "-m", "pytest", "-q", "-p", "no:cacheprovider"]
    if options.transport:
        command += ["-p", "zig_transport_plugin"]
    if options.filter:
        command += ["-k", options.filter]
    files.insert(0, os.path.join(ROOT, "tests/sdk/pysdk_cases.py"))
    jobs = []
    for n in range(GROUPS):
        report = os.path.join(place, "report%d.xml" % n)
        log = open(os.path.join(place, "log%d" % n), "w+")
        jobs.append((subprocess.Popen(command + ["--junitxml", report] + files[n::GROUPS], cwd=sdk, env=env, stdout=log, stderr=log, start_new_session=True), report, log))
    bad = passed = 0
    for process, report, log in jobs:
        try:
            process.wait(LIMIT)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, 9)
            print("FAIL: a group of tests did not finish in %d s" % LIMIT)
            bad += 1
        found = list(results(report))
        if process.returncode not in (0, 1, 5) and not found:
            log.seek(0)
            print("FAIL: pytest did not run\n" + log.read()[-3000:])
            bad += 1
        for name, state, message in found:
            reason = next((r for k, r in either.items() if name == k.replace(".py", "")), None)
            if state == "passed":
                passed += 1
            elif state == "failed" or reason is None:
                print("%s %s\n  %s" % ("FAIL" if state == "failed" else "SKIPPED", name, message.strip().replace("\n", "\n  ")))
                bad += 1
            else:
                print("skipped %s: %s" % (name, reason))
    print("%d passed, %d unexpected" % (passed, bad))
    shutil.rmtree(place, ignore_errors=True)
    sys.stdout.flush()
    os._exit(1 if bad or not passed else 0)


if __name__ == "__main__":
    main()
