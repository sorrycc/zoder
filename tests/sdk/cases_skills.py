"""Skills: what the host can choose, and what a skill changes."""

import json
import os

from harness import Session, check, equal, text, tools


def md(front, body):
    return "---\n%s\n---\n%s\n" % (front, body)


def begin(model, skills, *script, init=None, args=("--disable-builtin-skills",), **more):
    files = {".qoder/skills/%s/SKILL.md" % n: body for n, body in skills.items()}
    s = Session(model, list(script) or [text("done")], files=files, args=args, **more)
    s.frames_of_init = s.init(**(init or {}))
    return s


def sent(s, number=0):
    return json.dumps(s.requests()[number]["body"]["messages"])


def body_of(s, number):
    """The user messages behind the last tool result of a request."""
    out = []
    for m in reversed(s.requests()[number]["body"]["messages"]):
        if m["role"] != "user":
            return out
        out += [b["text"] for b in m["content"]] if isinstance(m["content"], list) else [m["content"]]


SKILLS = {"one": md("description: First\nargument-hint: '[x]'", "One body"), "two": md("description: Second", "Two body"), "pack": md("user-invocable: false\ndescription: Third", "Three body")}


def test_allowlist(model):
    s = begin(model, SKILLS, tools(("Skill", {"skill": "two"}), ("Skill", {"skill": "one"})), text("done"), init={"skills": ["one"]})
    with s:
        first = s.frames_of_init
        equal(first["skills"], [{"name": "one", "description": "First", "argumentHint": "[x]"}])
        equal([x["name"] for x in first["commands"]], ["compact", "goal", "one", "two"])
        frame = next(f for f in s.frames if f["type"] == "system")
        equal((frame["skills"], frame["slash_commands"]), (["one", "pack", "two"], ["compact", "goal", "one", "two"]))
        s.user("go")
        equal(s.tool_result()["content"], "<tool_use_error>Skill \"two\" is not in this session's skills allowlist.</tool_use_error>")
        equal(s.tool_result()["content"], "Launching skill: one")
        s.result()
        check("- one: First" in sent(s) and "- two" not in sent(s), "wrong list")
        # The user is not limited.
        s.user("/two now")
        s.result()
        check("Two body\\n\\nARGUMENTS: now" in sent(s, 2), "not started")


def test_rights_end_with_the_turn(model):
    skill = {"push": md("description: d\nallowed-tools: Bash(touch *)", "Go")}
    calls = [tools(("Bash", {"command": "touch a"}))]
    s = begin(model, skill, tools(("Skill", {"skill": "push"})), *calls, text("one"), *calls, text("two"), settings={"permissions": {"allow": ["Skill(push)"]}})
    with s:
        s.user("go")
        equal(s.tool_result()["content"], "Launching skill: push")
        check(not s.tool_result().get("is_error"), "refused")
        s.result()
        check(os.path.exists(s.path("a")), "not run")
        s.user("again")
        check(s.tool_result()["is_error"], "still allowed")
        s.result()


def test_model_and_effort(model):
    skills = {"big": md("description: d\nmodel: p/m2", "Go"), "none": md("description: d\nmodel: p/m9", "Go")}
    s = begin(model, skills, text("one"), text("two"), tools(("Skill", {"skill": "none"})), text("never"))
    with s:
        s.user("/big")
        s.result()
        s.user("plain")
        s.result()
        equal([r["body"]["model"] for r in s.requests()], ["m2", "m1"])
        s.user("go")
        r = s.result()
        check(r["errors"][0].startswith('Skill model "p/m9" is not available'), r["errors"])


def test_hooks_of_a_skill(model):
    """They count from the start of the skill, and only once each."""
    hook = 'description: d\nhooks:\n  PreToolUse:\n    - matcher: Bash\n      hooks:\n        - {type: command, command: "echo ran >> $QODER_PROJECT_DIR/log"}'
    call = tools(("Bash", {"command": "true"}))
    s = begin(model, {"h": md(hook, "Go")}, call, tools(("Skill", {"skill": "h"})), call, tools(("Skill", {"skill": "h"})), call, text("done"), args=["--yolo", "--disable-builtin-skills"])
    with s:
        s.user("go")
        s.result()
        equal(open(s.path("log")).read(), "ran\nran\n")


def test_commands_in_the_text(model):
    skills = {
        "ok": md("description: d\nallowed-tools: Bash(printf *)", "A !`printf '%s' \"$PWD\"` B !`printf two`"),
        "no": md("description: d", "A !`touch x` B"),
        "arg": md("description: d", "!`echo $0`"),
        "slow": md("description: d", "!`sleep 30`"),
        "ps": md("description: d\nshell: powershell\nallowed-tools: Bash(touch *)", "A !`touch x` B"),
    }
    s = begin(model, skills, text("one"), text("two"))
    with s:
        s.user("/ok")
        s.result()
        check("A %s B two" % s.cwd in sent(s), sent(s)[-300:])
        s.user("/no")
        r = s.result()
        equal(r["errors"], ['Shell command failed for pattern "!`touch x`" in skill "no": Shell command permission denied for skill "no": touch x'])
        check(not os.path.exists(s.path("x")), "it ran")
        # Bash does not run what was written for another shell.
        s.user("/ps")
        check("PowerShell" in s.result()["errors"][0] and not os.path.exists(s.path("x")), "it ran")
        # What an argument brings along is checked too.
        s.user('/arg "a; touch x"')
        check(s.result()["is_error"] and not os.path.exists(s.path("x")), "it ran")
        s.user("still here")
        s.result()


def test_commands_can_be_switched_off(model):
    with begin(model, {"a": md("description: d", "A !`touch x`\n```!\ntouch y\n```\nB")}, settings={"skills": {"disableShellExecution": True}}, args=["--yolo", "--disable-builtin-skills"]) as s:
        s.user("/a")
        s.result()
        off = "[shell command execution disabled by policy]"
        check("A %s\\n%s\\nB" % (off, off) in sent(s), sent(s)[-300:])
        check(not os.path.exists(s.path("x")) and not os.path.exists(s.path("y")), "it ran")


def test_interrupt_while_it_is_filled_in(model):
    with begin(model, {"slow": md("description: d", "!`touch started; sleep 20`")}, text("next"), args=["--yolo", "--disable-builtin-skills"]) as s:
        s.user("/slow")
        while not os.path.exists(s.path("started")):
            pass
        s.ask("interrupt")
        check(s.result(5)["is_error"], "went on")
        s.user("more")
        equal(s.result()["result"], "next")


def test_a_fork_that_the_user_starts(model):
    s = begin(model, {"f": md("description: d\ncontext: fork", "Go")}, text("apart"), text("done"))
    with s:
        s.user("/f")
        equal(s.result()["result"], "apart")
        # The conversation does not hear of it.
        s.user("go")
        equal(s.result()["result"], "done")
        check("apart" not in json.dumps(s.requests()[1]["body"]["messages"][1:]), "told")


def test_after_a_compaction(model):
    s = begin(model, SKILLS, tools(("Skill", {"skill": "one"})), text("x " * 2000), text("<summary>S</summary>"), text("done"))
    with s:
        s.user("go " * 2000)
        s.result()
        s.user("/compact")
        s.result()
        s.user("more")
        s.result()
        last = sent(s, 3)
        check("### Historical skill: one\\nPath: %s" % s.path(".qoder/skills/one/SKILL.md") in last and "One body" in last, "forgotten")
        equal(last.count("- two: Second"), 1)


def test_broken_files(model):
    """A restriction that cannot be read must not disappear."""
    skills = {"bad": "---\ndescription: d\n[\nallowed-tools: Read\n---\nx", "odd": "---\ndescription: d\n[\n---\nx"}
    with begin(model, skills) as s:
        equal([x["name"] for x in s.frames_of_init["skills"]], ["odd"])
        check("Ignoring skill" in s.stderr() and "/bad/" in s.stderr(), s.stderr())


def test_list_fits_the_model(model):
    """The list gets its share of the context of the model that is chosen now."""
    skills = {"s%d" % n: md("description: " + "about it " * 30, "x") for n in range(8)}
    settings = {"model": {"preferences": {"p/m2": {"contextWindow": 1000}}}}
    with begin(model, skills, settings=settings) as s:
        s.ok("set_model", model="p/m2")
        s.user("go")
        s.result()
        check("- s1" in sent(s) and "about it" not in sent(s), sent(s)[:2000])
