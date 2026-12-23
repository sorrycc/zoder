"""Agents that a call waits for, as the host sees them."""

import os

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
