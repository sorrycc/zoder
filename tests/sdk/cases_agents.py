"""Agents that a call waits for, as the host sees them, and those it defines."""

import json
import os
import sys
import time

from cases_background import routes
from cases_permission import STDIO, bash, begin
from harness import Session, check, equal, text, tools


def agent(prompt, **more):
    return ("Agent", {"description": "About " + prompt, "prompt": prompt, "run_in_background": False, **more})


def result_of(s, call):
    """The result of a call, wherever it was made."""
    f = s.until(lambda f: f["type"] == "user" and any(b.get("tool_use_id") == call for b in f["message"]["content"]), "result of " + call)
    return f, f["message"]["content"][0]


def test_questions_of_an_agent(model):
    script = [tools(agent("touch")), tools(bash("touch made")), text("made it"), text("done")]
    with begin(model, *script) as s:
        q = s.incoming_request("can_use_tool")
        check(q["request"]["agent_id"].startswith("a"), "no agent id")
        s.reply(q, {"behavior": "allow"})
        f, r = result_of(s, "call_2_0")
        equal(f["parent_tool_use_id"], "call_1_0")
        f, r = result_of(s, "call_1_0")
        equal((f["parent_tool_use_id"], r["content"]), (None, "made it"))
        equal(s.result()["result"], "done")
        check(os.path.exists(s.path("made")), "did not run")


def test_a_refusal_with_interrupt_stops_only_the_agent(model):
    script = [tools(agent("touch")), tools(bash("touch made")), text("goes on")]
    with begin(model, *script) as s:
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "deny", "message": "stop", "interrupt": True})
        _, r = result_of(s, "call_1_0")
        equal((r["is_error"], r["content"]), (True, "Agent did not complete its task (ABORTED).\n\nOperation cancelled by user"))
        done = s.result()
        equal((done["result"], done["permission_denials"]), ("goes on", []))
        check(not os.path.exists(s.path("made")), "ran")


def test_an_interrupt_ends_agents_and_their_questions(model):
    script = [tools(agent("touch")), tools(bash("touch made")), text("two")]
    with begin(model, *script) as s:
        q = s.incoming_request("can_use_tool")
        s.ask("interrupt")
        s.cancel_of(q)
        equal(s.result()["terminal_reason"], "aborted_tools")
        s.user("again")
        equal(s.result()["result"], "two")


def test_stopping_an_agent_by_its_task(model):
    script = [tools(agent("wait")), tools(bash("sleep 60")), text("goes on")]
    with begin(model, *script, args=["--allowed-tools", "Bash(sleep 60)"]) as s:
        task = s.until(lambda f: f.get("subtype") == "task_started", "task")["task_id"]
        s.until(lambda f: f.get("subtype") == "task_progress", "progress")
        s.ok("stop_task", task_id=task)
        equal(s.until(lambda f: f.get("subtype") == "task_notification", "end")["status"], "stopped")
        equal(s.result()["result"], "goes on")


def test_stopping_an_agent_takes_its_question_back(model):
    script = [tools(agent("touch")), tools(bash("touch made")), text("goes on")]
    with begin(model, *script) as s:
        task = s.until(lambda f: f.get("subtype") == "task_started", "task")["task_id"]
        q = s.incoming_request("can_use_tool")
        s.ok("stop_task", task_id=task)
        s.cancel_of(q)
        equal(s.result()["result"], "goes on")
        check(not os.path.exists(s.path("made")), "ran")


def test_text_of_agents_is_optional(model):
    script = [tools(agent("look")), text("found"), text("done")]
    for on in (False, True):
        with Session(model, script, args=STDIO) as s:
            s.init(forwardSubagentText=on)
            s.user("go")
            s.result()
            said = [f for f in s.frames if f["type"] == "assistant" and f["parent_tool_use_id"] == "call_1_0"]
            equal(len(said), int(on))


# ---- agents of the host -----------------------------------------------------

GREETER = {"description": "Greets", "prompt": "You are the greeter.", "tools": ["Read"], "maxTurns": 2}


def test_agents_of_the_host(model):
    script = [tools(agent("look", subagent_type="greeter")), text("seen"), text("done")]
    # The project has one with this name, too, and one of the two is broken.
    files = {".qoder/agents/greeter.md": "---\nname: greeter\ndescription: Old\n---\nOld."}
    with Session(model, script, args=STDIO, files=files) as s:
        reply = s.init(agents={"greeter": GREETER, "smart": {"description": "d", "prompt": "p", "model": "p/m1", "effort": "high"}})
        known = {a["name"]: a for a in reply["agents"]}
        equal(known["greeter"], {"name": "greeter", "description": "Greets"})
        check("general-purpose" in known and "smart" not in known, known)
        equal([f["name"] for f in reply["agents_failed"]], ["smart"])
        check("does not support configurable reasoning effort" in reply["agents_failed"][0]["error"], reply["agents_failed"])
        s.user("go")
        equal(s.result()["result"], "done")
        first = next(f for f in s.frames if f.get("subtype") == "init")
        check("greeter" in first["agents"], first["agents"])
        body = s.requests()[1]["body"]
        check("You are the greeter." in json.dumps(body["messages"][0]), body["messages"][0])
        equal([t["function"]["name"] for t in body["tools"]], ["Read"])


def test_agents_of_the_host_that_make_no_sense(model):
    with Session(model, [text("fine")]) as s:
        reply = s.init(agents={"a": {}})
        check("description: must be a non-empty string" in reply["agents_failed"][0]["error"], reply)
        s.user("go")
        equal(s.result()["result"], "fine")


def test_the_main_conversation_as_an_agent(model):
    both = {"greeter": {**GREETER, "model": "p/m2", "tools": ["Read", "Agent(Plan)"]}}
    for more, prompt in (({}, "You are the greeter."), ({"systemPrompt": "The host wins."}, "The host wins.")):
        script = [tools(agent("x", subagent_type="Explore")), text("one")]
        with Session(model, script, args=["--agent", "greeter", "--system-prompt", "Not this."]) as s:
            s.init(agents=both, **more)
            s.user("go")
            s.result()
            body = s.requests()[0]["body"]
            system = json.dumps(body["messages"][0])
            check(prompt in system and "Not this." not in system, system)
            equal((body["model"], [t["function"]["name"] for t in body["tools"]]), ("m2", ["Agent", "Read"]))
            check("not allowed by current permission settings" in s.requests()[1]["body"]["messages"][-1]["content"], "Explore was started")


# ---- MCP servers and skills of agents ---------------------------------------

# A `sleep` alone is refused.
WAITS = "until [ -e never ]; do sleep 0.1; done"
SERVER = os.path.realpath(os.path.join(os.path.dirname(__file__), "../fixtures/mcp/server.py"))


def session_agent(**more):
    return ["--agent", "one", "--agents", json.dumps({"one": {"description": "One", "prompt": "You are one.", **more}})]


def test_the_initial_prompt_of_an_agent_waits_for_slow_input(model):
    with Session(model, [text("done")], args=session_agent(initialPrompt="Start here."), sdk=False, text_prompt="") as s:
        time.sleep(4)  # longer than the program waits when it has a prompt
        equal(len(s.requests()), 0, "requests before the input")
        s.raw("hello")
        s.end()
        equal(s.result()["result"], "done")
        said = json.dumps(s.requests()[0]["body"]["messages"][-1])
        check("Start here." in said and "hello" in said, said)
        s.exit(0)


def test_the_model_of_an_agent_needs_no_default(model):
    for wanted, code in ("p/m2", 0), (None, 42):
        more = {"model": wanted} if wanted else {}
        with Session(model, [text("done")], args=session_agent(**more), sdk=False, text_prompt="hi", model_flag=False) as s:
            s.end()
            s.exit(code)
            equal([r["body"]["model"] for r in s.requests()], ["m2"] if wanted else [])


def own(*words, **more):
    server = {"command": sys.executable, "args": [SERVER, "names=echo", *words]}
    return {"own": {"description": "Own", "prompt": "You are own.", "mcpServers": [{"own": server}], **more}}


def ended(s, name="pid"):
    """The server has started, and is gone."""
    deadline = time.monotonic() + 10
    while True:
        try:
            with open(s.path(name)) as f:
                os.kill(int(f.read()), 0)
        except (ProcessLookupError, ValueError, FileNotFoundError) as e:
            if isinstance(e, ProcessLookupError):
                return
        check(time.monotonic() < deadline, "the server still runs, or never did")
        time.sleep(0.02)


def names(request):
    return [t["function"]["name"] for t in request["body"]["tools"]]


def test_a_server_of_one_agent(model):
    script = {"work": [tools(("mcp__own__echo", {"text": "x"})), text("used")], "look": [text("none")]}
    main = [tools(agent("work", subagent_type="own"), agent("look")), text("done")]
    with Session(model, routes(main, **script), args=STDIO + ["--yolo"]) as s:
        s.init(agents=own("pid=pid"))
        s.user("go")
        equal(s.result()["result"], "done")
        ended(s)
        has = ["mcp__own__echo" in names(r) for r in s.requests()]
        equal((len(has), sum(has)), (5, 2))


def test_a_server_changes_its_tools_while_an_agent_calls_one(model):
    # The call is held up by a hook while another agent gets a new list.
    slow = {"PreToolUse": [{"matcher": "mcp__own__echo", "hooks": [{"type": "command", "command": "touch held; sleep 1.5"}]}]}
    wait = bash("until [ -e held ]; do sleep 0.02; done")
    script = {
        "echo": [tools(("mcp__own__echo", {"text": "x"})), text("used")],
        "change": [tools(wait), tools(("mcp__own__change", {})), text("changed")],
    }
    main = [tools(agent("echo", subagent_type="own"), agent("change", subagent_type="own")), text("done")]
    server = {"command": sys.executable, "args": [SERVER, "names=echo,change"]}
    with Session(model, routes(main, **script), args=STDIO + ["--yolo"], settings={"hooks": slow}) as s:
        s.init(agents={"own": {"description": "Own", "prompt": "You are own.", "mcpServers": [{"own": server}]}})
        s.user("go")
        equal(s.result()["result"], "done")
        said = [f["message"]["content"][0] for f in s.frames if f["type"] == "user" and f.get("parent_tool_use_id") and f["message"]["content"][0]["type"] == "tool_result"]
        check(any("x" == c["content"] or "'x'" in str(c["content"]) for c in said), said)


def test_the_server_of_an_agent_that_is_stopped(model):
    script = {"work": [tools(bash(WAITS)), text("never")]}
    with Session(model, routes([tools(agent("work", subagent_type="own")), text("done")], **script), args=STDIO + ["--yolo"]) as s:
        s.init(agents=own("pid=pid"))
        s.user("go")
        task = s.until(lambda f: f.get("subtype") == "task_progress", "progress")["task_id"]
        s.ok("stop_task", task_id=task)
        equal(s.result()["result"], "done")
        ended(s)


def test_the_server_of_an_agent_that_does_not_start(model):
    # A server that takes its time, an interrupt, and a start that fails later.
    with Session(model, [tools(agent("work", subagent_type="own")), text("two")], args=STDIO + ["--yolo"]) as s:
        s.init(agents=own("pid=pid", "slow=30"))
        s.user("go")
        s.until(lambda f: f.get("subtype") == "task_started", "task")
        while not os.path.exists(s.path("pid")):
            time.sleep(0.02)
        s.ask("interrupt")
        equal(s.result(5)["terminal_reason"], "aborted_tools")
        ended(s)
    files = {".qoder/skills/bad/SKILL.md": "x !`npm publish` y"}
    with Session(model, [tools(agent("work", subagent_type="own")), text("done")], args=STDIO, files=files) as s:
        s.init(agents=own("pid=pid", skills=["bad"]))
        s.user("go")
        equal(s.result()["result"], "done")
        ended(s)
        equal(len(s.requests()), 2)


def test_a_server_outlives_the_agent_that_has_it(model):
    script = {
        "above": [tools(("Agent", {"description": "Below", "prompt": "below"})), text("over")],
        "below": [tools(bash("until [ -e go ]; do sleep 0.02; done")), tools(("mcp__own__echo", {"text": "still here"})), text("used")],
    }
    main = [tools(agent("above", subagent_type="own")), text("done"), text("heard")]
    with Session(model, routes(main, **script), args=STDIO + ["--yolo"], env={"QODER_CLI_MAX_SUBAGENT_SPAWN_DEPTH": "2"}) as s:
        s.init(agents=own("pid=pid"))
        s.user("go")
        equal(s.result()["result"], "done")
        with open(s.path("go"), "w"):
            pass
        found = s.until(lambda f: f["type"] == "user" and "still here" in json.dumps(f["message"]["content"]), "answer of the server")
        check(not found["message"]["content"][0].get("is_error"), found)
        ended(s)


def test_a_skill_that_fails_starts_no_agent(model):
    skill = "---\ndescription: d\n---\n"
    files = {".qoder/skills/one/SKILL.md": skill + "One", ".qoder/skills/two/SKILL.md": skill + "Two !`npm publish`"}
    call = tools(agent("work", subagent_type="able"))
    script = [call, tools(agent("work", subagent_type="fine")), text("ran"), text("done")]
    agents = {name: {"description": "d", "prompt": "p", "skills": skills} for name, skills in (("able", ["one", "two"]), ("fine", ["one"]))}
    # There is only one slot, so the second one needs that of the first.
    with Session(model, script, args=STDIO, files=files, env={"QODER_CLI_MAX_CONCURRENT_SUBAGENTS": "1"}) as s:
        s.init(agents=agents)
        s.user("go")
        first = s.tool_result()["content"]
        check(first.startswith("Agent 'able' failed. Error: Shell command failed for pattern"), first)
        equal(s.result()["result"], "done")
        equal(len(s.requests()), 4)


def test_a_skill_in_an_agent_can_be_asked_about(model):
    files = {".qoder/skills/apart/SKILL.md": "---\ndescription: d\ncontext: fork\n---\nTouch it"}
    script = [tools(("Skill", {"skill": "apart"})), tools(bash("touch made")), text("made"), text("done")]
    with begin(model, *script, files=files, args=["--allowed-tools", "Skill(apart)"]) as s:
        q = s.incoming_request("can_use_tool")
        equal(q["request"]["tool_name"], "Bash")
        s.reply(q, {"behavior": "allow"})
        equal(s.result()["result"], "done")
        check(os.path.exists(s.path("made")), "did not run")
        check(not [f for f in s.frames if f.get("subtype", "").startswith("task_")], "a frame about its task")


def test_an_interrupt_ends_a_skill_that_the_user_started(model):
    files = {".qoder/skills/apart/SKILL.md": "---\ndescription: d\ncontext: fork\n---\nWait"}
    with Session(model, [tools(bash(WAITS)), text("two")], args=STDIO + ["--yolo"], files=files) as s:
        s.init()
        s.user("/apart")
        s.asked(1)
        time.sleep(0.3)
        s.ask("interrupt")
        equal(s.result(5)["subtype"], "error_during_execution")
        s.user("again")
        equal(s.result()["result"], "two")
