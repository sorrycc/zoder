"""Agents that run in the background, as the host sees them."""

import os
import subprocess
import time

from cases_permission import STDIO, bash
from harness import Session, check, equal, text, tools

TEAMS = {"QODER_AGENT_TEAMS": "1"}


def later(prompt, **more):
    return ("Agent", {"description": "About " + prompt, "prompt": prompt, **more})


def routes(main, **agents):
    """Agents get their answers by their prompt, whatever comes first."""
    seen = {}

    def script(body, number):
        first = next(m for m in body["messages"] if m["role"] == "user")["content"]
        texts = [first] if isinstance(first, str) else [b.get("text", "") for b in first]
        name = next((k for k in agents if k in texts), None)
        replies = agents[name] if name else main
        seen[name] = seen.get(name, 0) + 1
        return replies[min(seen[name], len(replies)) - 1]

    return script


class Run:
    def __init__(self, model, main, args=(), env=None, **agents):
        self.s = Session(model, routes(main, **agents), args=STDIO + list(args), env=env)

    def __enter__(self):
        s = self.s.__enter__()
        s.init()
        s.user("go")
        return s

    def __exit__(self, *rest):
        return self.s.__exit__(*rest)


def is_end(f):
    return f.get("subtype") == "task_notification"


def ends(s):
    return [f for f in s.frames if is_end(f)]


def eventually(condition, what):
    deadline = time.monotonic() + 15
    while not condition():
        check(time.monotonic() < deadline, "no " + what)
        time.sleep(0.01)


def answered(s):
    """The first turn has ended. Its result can come before frames of agents."""
    eventually(lambda: any(f["type"] == "result" for f in s.frames), "result")


def started(s):
    return s.until(lambda f: f.get("subtype") == "task_started", "task")["task_id"]


def test_questions_outlive_the_turn(model):
    main = [tools(later("one"), later("two")), text("waiting"), text("heard"), text("heard")]
    with Run(model, main, one=[tools(bash("touch one")), text("1")], two=[tools(bash("touch two")), text("2")]) as s:
        a, b = s.incoming_request("can_use_tool"), s.incoming_request("can_use_tool")
        check(a["request"]["agent_id"] != b["request"]["agent_id"], "the same agent")
        answered(s)
        s.reply(b, {"behavior": "allow"})
        s.until(is_end, "end of the second")
        check(os.path.exists(s.path(b["request"]["input"]["command"][6:])), "did not run")
        s.reply(a, {"behavior": "allow"})
        s.until(is_end, "end of the first")
        check(os.path.exists(s.path("one")) and os.path.exists(s.path("two")), "did not run")
        check(not any(f["type"] == "control_cancel_request" for f in s.frames), "a question was taken back")


def test_stopping_one_agent_keeps_the_question_of_the_other(model):
    main = [tools(later("one"), later("two")), text("waiting"), text("heard")]
    with Run(model, main, one=[tools(bash("touch one")), text("1")], two=[tools(bash("touch two")), text("2")]) as s:
        a, b = s.incoming_request("can_use_tool"), s.incoming_request("can_use_tool")
        s.ok("stop_task", task_id=a["request"]["agent_id"])
        s.cancel_of(a)
        equal(s.until(is_end, "end")["status"], "stopped")
        s.reply(a, {"behavior": "allow"})  # too late
        s.reply(b, {"behavior": "allow"})
        equal(s.until(is_end, "end")["status"], "completed")
        equal(sum(f["type"] == "control_cancel_request" for f in s.frames), 1)
        made = [n for n in ("one", "two") if os.path.exists(s.path(n))]
        equal(made, [b["request"]["input"]["command"][6:]])


def test_an_interrupt_leaves_the_agent_and_its_question_alone(model):
    main = [tools(later("one")), text("long", hang=20), text("heard")]
    with Run(model, main, one=[tools(bash("touch made")), text("found")]) as s:
        q = s.incoming_request("can_use_tool")
        s.asked(3)
        s.ok("interrupt")
        equal(s.result()["subtype"], "error_during_execution")
        s.quiet(lambda f: f["type"] == "control_cancel_request", "cancel of the question")
        s.reply(q, {"behavior": "allow"})
        equal(s.until(is_end, "end")["status"], "completed")
        r = s.result()
        equal((r["result"], r["origin"]), ("heard", {"kind": "task-notification"}))
        check(os.path.exists(s.path("made")), "did not run")


def test_a_refusal_with_interrupt_stops_only_the_agent(model):
    main = [tools(later("one")), text("main goes on", delay=1.5), text("heard")]
    with Run(model, main, one=[tools(bash("touch made")), text("never")]) as s:
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "deny", "message": "not that", "interrupt": True})
        end = s.until(is_end, "end")
        equal((end["status"], end["summary"]), ("failed", 'Agent "About one" failed: not that'))
        r = s.result()
        equal((r["result"], r["is_error"]), ("main goes on", False))
        equal(s.result()["result"], "heard")
        check(not os.path.exists(s.path("made")), "ran")


def test_stopping_a_running_command(model):
    main = [tools(later("one")), text("waiting"), text("never")]
    marker = "sleep 61.%d" % os.getpid()
    with Run(model, main, args=["--dangerously-skip-permissions"], one=[tools(bash("touch up; %s; true" % marker)), text("never")]) as s:
        task = started(s)
        eventually(lambda: os.path.exists(s.path("up")), "command")
        request = s.ask("stop_task", task_id=task)
        s.response(request)
        end = s.until(is_end, "end")
        equal((end["task_id"], end["status"]), (task, "stopped"))
        at = [i for i, f in enumerate(s.frames) if f is end][0]
        reply = [i for i, f in enumerate(s.frames) if f["type"] == "control_response" and f["response"]["request_id"] == request][0]
        check(reply < at, "the frames came before the answer")
        deadline = time.monotonic() + 2
        while marker in subprocess.run(["ps", "-axww", "-o", "command"], capture_output=True, text=True).stdout:
            check(time.monotonic() < deadline, "the command still runs")
            time.sleep(0.05)
        s.ok("stop_task", task_id=task)
        s.quiet(is_end, "second end")
        equal([f["status"] for f in ends(s)], ["stopped"])
        s.quiet(lambda f: f["type"] == "result" and f["result"] == "never", "turn about the stopped agent")


def test_an_agent_goes_on_with_its_task_id(model):
    main = [tools(later("park")), text("waiting"), text("first"), text("second")]
    park = [tools(bash("sleep 1; echo hey", run_in_background=True)), text("interim"), text("final")]
    with Run(model, main, args=["--dangerously-skip-permissions"], park=park) as s:
        task = started(s)
        for summary in ("is waiting on its own background work", "finished"):
            end = s.until(lambda f: is_end(f) and f["task_id"] == task, "end")
            equal(end["summary"], 'Agent "About park" ' + summary)
        while s.result()["result"] != "second":
            pass


def test_cron_fires_when_idle_and_waits_while_busy(model):
    env = {"ZODER_TEST_TOOLS": "1", "ZODER_TEST_CRON_FIRE_MS": "150"}
    main = [
        tools(("CronCreate", {"cron": "*/5 * * * *", "prompt": "check build", "maxTurns": 2})),
        text("scheduled"),
        text("fire-1"),
        text("user-turn-done", delay=0.45),
        text("fire-2"),
        text("stopped-notice"),
    ]
    with Run(model, main, env=env) as s:
        r0 = s.result()
        equal((r0["result"], r0["is_error"]), ("scheduled", False))
        # First cron fire starts a turn once idle.
        r1 = s.result()
        equal((r1["result"], r1["origin"]), ("fire-1", {"kind": "task-notification"}))
        # Start a slow user turn; the 2nd fire becomes due during it and must wait until idle.
        s.user("busy work")
        r2 = s.result()
        equal((r2["result"], r2.get("origin")), ("user-turn-done", None))
        r3 = s.result()
        equal((r3["result"], r3["origin"]), ("fire-2", {"kind": "task-notification"}))
        # 3rd due tick hits maxTurns=2 and emits a budget-exhausted notice.
        r4 = s.result()
        equal((r4["result"], r4["origin"]), ("stopped-notice", {"kind": "task-notification"}))
        req_msgs = s.requests()[-1]["body"]["messages"]
        check(any("stopped: it used 2 of 2 turns" in str(m) for m in req_msgs), "missing maxTurns stop notice")


def test_schedule_wakeup_sticky_max_turns_and_cron_delete(model):
    import re
    env = {"ZODER_TEST_TOOLS": "1", "ZODER_TEST_WAKEUP_MS": "120", "ZODER_TEST_CRON_FIRE_MS": "250"}
    step = {"n": 0}

    def script(body, number):
        step["n"] += 1
        n = step["n"]
        if n == 1:
            return tools(
                ("CronCreate", {"cron": "*/5 * * * *", "prompt": "will cancel"}),
                ("ScheduleWakeup", {"delaySeconds": 10, "reason": "poll", "prompt": "tick-one", "maxTurns": 2}),
            )
        if n == 2:
            joined = str(body["messages"])
            m = re.search(r"Scheduled recurring job ([0-9a-f]{8})", joined)
            check(m is not None, "missing cron id in tool result")
            return tools(("CronDelete", {"id": m.group(1)}))
        if n == 3:
            return tools(("CronList", {}))
        if n == 4:
            return text("armed")
        if n == 5:
            return tools(("ScheduleWakeup", {"delaySeconds": 9999, "reason": "poll2", "prompt": "tick-two"}))
        if n == 6:
            return text("wake-1")
        if n == 7:
            return tools(("ScheduleWakeup", {"delaySeconds": 120, "reason": "poll3", "prompt": "tick-three"}))
        if n == 8:
            return text("wake-2")
        return text("loop-ended")

    with Session(model, script, args=STDIO, env=env) as s:
        s.init()
        s.user("go")
        r0 = s.result()
        equal((r0["result"], r0["is_error"]), ("armed", False))
        tool_results = [f for f in s.frames if f["type"] == "user" and any(b.get("type") == "tool_result" for b in f["message"]["content"])]
        check(any("clamped to 60s" in str(f) for f in tool_results), "missing 60s clamp note")
        check(any("Cancelled job " in str(f) for f in tool_results), "missing CronDelete confirmation")
        check(any("No scheduled jobs." in str(f) for f in tool_results), "expected empty CronList after delete")
        # Wakeup 1 fires and re-arms without maxTurns (sticky cap holds).
        r1 = s.result()
        equal((r1["result"], r1["origin"]), ("wake-1", {"kind": "task-notification"}))
        # Wakeup 2 fires and re-arms again; 3rd firing hits sticky maxTurns=2.
        r2 = s.result()
        equal((r2["result"], r2["origin"]), ("wake-2", {"kind": "task-notification"}))
        r3 = s.result()
        equal((r3["result"], r3["origin"]), ("loop-ended", {"kind": "task-notification"}))
        req_msgs = s.requests()[-1]["body"]["messages"]
        check(any("Loop stopped: it used 2 of 2 turns" in str(m) for m in req_msgs), "missing wakeup maxTurns stop notice")
        check(not any("will cancel" in str(m) and "[Running scheduled task" in str(m) for m in req_msgs), "deleted cron job still fired")


def test_a_message_starts_a_new_task(model):
    main = [tools(later("look")), text("waiting"), tools(("SendMessage", {"to": "general-purpose", "summary": "more", "message": "go on"})), text("sent"), text("heard")]
    with Run(model, main, env=TEAMS, look=[text("found"), text("again")]) as s:
        first = s.until(is_end, "end")["task_id"]
        second = s.until(is_end, "end")["task_id"]
        check(first != second, "the same task")
        while s.result()["result"] != "heard":
            pass


def test_what_an_agent_writes_to_the_main_conversation(model):
    main = [tools(later("tell")), text("waiting"), text("heard"), text("heard")]
    tell = [tools(("SendMessage", {"to": "main", "summary": "hi", "message": "hello"}), delay=0.5), text("told", delay=0.5)]
    with Run(model, main, env=TEAMS, tell=tell) as s:
        task = started(s)
        s.result()
        equal(s.result()["origin"], {"kind": "peer", "from": "general-purpose", "senderTaskId": task, "name": "general-purpose", "body": "hello"})


def test_reports_wait_for_the_user_after_a_hopeless_error(model):
    main = [tools(later("look")), {"status": 403}, text("back")]
    with Run(model, main, look=[text("found", delay=0.7)]) as s:
        equal(s.result()["is_error"], True)
        s.until(is_end, "end")
        s.quiet(lambda f: f["type"] == "result", "turn about the report")
        s.user("again")
        report = s.result()
        equal((report["result"], report["origin"]), ("back", {"kind": "task-notification"}))
        equal(s.result()["result"], "back")


def test_the_end_of_the_input(model):
    main = [tools(later("ask")), text("waiting"), text("heard")]
    with Run(model, main, ask=[tools(bash("touch made")), text("could not")]) as s:
        s.incoming_request("can_use_tool")
        answered(s)
        s.end()
        # Nobody can answer any more, but the agent goes on.
        equal(s.until(is_end, "end")["status"], "completed")
        s.until(lambda f: f["type"] == "result" and f["result"] == "heard", "answer to the report")
        s.exit(0)
        check(not os.path.exists(s.path("made")), "ran")


def test_the_end_of_the_session(model):
    main = [tools(later("slow")), text("waiting")]
    with Run(model, main, args=["--dangerously-skip-permissions"], slow=[tools(bash("trap '' TERM; touch up; while :; do sleep 0.1; done")), text("never")]) as s:
        answered(s)
        eventually(lambda: os.path.exists(s.path("up")), "command")
        begin_ = time.monotonic()
        s.ok("end_session")
        s.exit(0)
        check(time.monotonic() - begin_ < 4.5, "took too long")
        equal([f["status"] for f in ends(s)], ["stopped"])


def test_a_new_mode_counts_for_running_agents(model):
    wait = bash("until [ -e go ]; do sleep 0.02; done")
    script = {"work": [tools(wait), tools(("Write", {"file_path": "made", "content": "x"})), text("ok")]}
    allowed = ["--allowed-tools", "Bash"]
    with Run(model, [tools(later("work")), text("waiting"), text("heard")], args=allowed, **script) as s:
        answered(s)
        s.ok("set_permission_mode", mode="acceptEdits")
        with open(s.path("go"), "w"):
            pass
        s.until(is_end, "end")
        check(os.path.exists(s.path("made")), "it was asked about")
