"""Queueing, interrupts, messages that join a running turn, exit codes."""

import json

from harness import Session, check, equal, lifecycle, text, tools, uid


def slow(ms=700, reply="echo"):
    return tools(("StubEcho", {"text": reply, "delay_ms": ms}))


def started(s, n):
    s.until(lambda f: f["type"] == "command_lifecycle" and f["command_uuid"] == uid(n) and f["state"] == "started", "start of %d" % n)
    s.asked(1)


def order(s, *kinds):
    """The types of the frames that matter, in order."""
    out = []
    for f in s.frames:
        kind = f["type"]
        if kind == "command_lifecycle":
            kind = "%s %s" % (f["command_uuid"][-1], f["state"])
        elif kind == "user":
            kind = "replay" if f.get("isReplay") else "tool"
        elif kind in ("system", "control_response"):
            continue
        out.append(kind)
    return out


def test_two_turns(model):
    with Session(model, [text("one"), text("two")]) as s:
        s.init()
        s.user("a", uuid=uid(1))
        equal(s.result()["result"], "one")
        s.user([{"type": "text", "text": "b"}])
        equal(s.result()["result"], "two")
        equal(len([m for m in s.requests()[1]["body"]["messages"] if m["role"] != "system"]), 3)
        s.end()
        s.exit(0)
        equal(order(s), ["1 queued", "1 started", "assistant", "result", "1 completed", "assistant", "result"])


def test_interrupt_and_go_on(model):
    with Session(model, [text("x", hang=10), text("two"), text("three")]) as s:
        s.init()
        s.user("a", uuid=uid(1))
        started(s, 1)
        s.user("b", uuid=uid(2))
        equal(s.ok("interrupt"), {"still_queued": [uid(2)]})
        r = s.result()
        equal((r["subtype"], r["errors"]), ("error_during_execution", ["Operation aborted"]))
        equal(s.result()["result"], "two")
        s.user("c")
        equal(s.result()["result"], "three")
        s.end()
        s.exit(0)  # the last result counts
        equal(lifecycle(s, uid(1)), ["queued", "started", "cancelled"])
        equal(lifecycle(s, uid(2)), ["queued", "started", "completed"])


def test_interrupt_a_tool(model):
    with Session(model, [slow(10_000), text("two")]) as s:
        s.init()
        s.user("a")
        s.until(lambda f: f["type"] == "assistant", "tool call")
        s.ok("interrupt")
        equal(s.result(5)["terminal_reason"], "aborted_tools")
        s.user("b")
        equal(s.result()["result"], "two")


def test_interrupt_while_idle(model):
    with Session(model, [text("one")]) as s:
        s.init()
        equal(s.ok("interrupt"), {"still_queued": []})
        s.user("a")
        equal(s.result()["result"], "one")


def test_interrupt_cancels_the_queue(model):
    with Session(model, [text("x", hang=10), text("again")]) as s:
        s.init()
        s.user("a", uuid=uid(1))
        started(s, 1)
        s.user("b", uuid=uid(2))
        s.user("c")
        equal(s.ok("interrupt", cancel_queued=True), {"still_queued": [], "cancelled": [uid(2)]})
        s.result()
        equal(lifecycle(s, uid(2)), ["queued", "cancelled"])
        s.quiet(lambda f: f["type"] == "assistant", "turn")
        # It was never kept, so the same id may come again.
        s.user("b", uuid=uid(2))
        equal(s.result()["result"], "again")


def test_cancel_one_message(model):
    with Session(model, [text("one", delay=0.5), text("two")]) as s:
        s.init()
        s.user("a", uuid=uid(1))
        started(s, 1)
        s.user("b", uuid=uid(2))
        equal(s.error("cancel_async_message"), "missing message_uuid")
        equal(s.ok("cancel_async_message", message_uuid=uid(2)), {"cancelled": True})
        equal(s.ok("cancel_async_message", message_uuid=uid(2)), {"cancelled": False})
        equal(s.ok("cancel_async_message", message_uuid=uid(1)), {"cancelled": False})
        s.end()
        s.exit(0)
        equal(len(s.requests()), 1)


def test_repeated_message(model):
    with Session(model, [text("one"), text("two")]) as s:
        s.init()
        s.user("a", uuid=uid(1))
        s.result()
        s.user("a", uuid=uid(1))
        s.end()
        s.exit(0)
        equal(len(s.requests()), 1)
        equal(lifecycle(s, uid(1)), ["queued", "started", "completed"])


def test_join_a_running_turn(model):
    with Session(model, [slow(), text("done")]) as s:
        s.init()
        s.user("a", uuid=uid(1))
        s.until(lambda f: f["type"] == "assistant", "tool call")
        s.user("late", uuid=uid(3), priority="later")
        s.user("join", uuid=uid(2))
        equal(s.result()["result"], "done")
        s.result()
        s.end()
        s.exit(0)
        # As recorded from qodercli 1.1.80.
        equal(order(s), ["1 queued", "1 started", "assistant", "3 queued", "2 queued", "tool", "replay", "2 started", "assistant",
                         "2 completed", "result", "1 completed", "3 started", "assistant", "result", "3 completed"])
        replay = next(f for f in s.frames if f.get("isReplay"))
        equal(replay["uuid"], uid(2))
        check("join" in json.dumps(s.requests()[1]["body"]["messages"][-1]), "the message did not reach the model")


def test_commands_do_not_join(model):
    with Session(model, [slow(400), text("one"), text("two")]) as s:
        s.init()
        s.user("a")
        s.until(lambda f: f["type"] == "assistant", "tool call")
        s.user("/nope")
        equal(s.result()["result"], "one")
        equal(s.result()["result"], "two")


def test_urgent_message(model):
    with Session(model, [text("x", hang=10), text("now")]) as s:
        s.init()
        s.user("a", uuid=uid(1))
        started(s, 1)
        s.user("b", uuid=uid(2), priority="now")
        equal(s.result()["errors"], ["Operation aborted"])
        equal(s.result()["result"], "now")


def test_message_without_a_turn(model):
    with Session(model, [text("one")]) as s:
        s.init()
        s.user("remember this", uuid=uid(1), shouldQuery=False)
        s.until(lambda f: f["type"] == "command_lifecycle" and f["state"] == "completed", "completed")
        equal(len(s.requests()), 0)
        s.user("a")
        s.result()
        check("remember this" in json.dumps(s.requests()[0]["body"]["messages"]), "the message is not in the history")


def test_unsupported_content(model):
    with Session(model, [text("one")]) as s:
        s.init()
        s.user([{"type": "audio", "source": {}}])
        equal(s.result()["errors"], ["Unsupported content block type: audio"])
        s.user([{"type": "image", "source": {}}])
        check("Invalid image block" in s.result()["errors"][0], "invalid image rejected")
        s.user("")
        s.user("a")
        equal(s.result()["result"], "one")
        s.end()
        s.exit(0)


def test_exit_code_of_the_last_result(model):
    with Session(model, [text("one"), {"status": 400, "message": "bad"}]) as s:
        s.init()
        s.user("a")
        s.result()
        s.user("b")
        equal(s.result()["is_error"], True)
        s.end()
        s.exit(1)


def test_model_change_during_a_turn(model):
    with Session(model, [slow(500), text("done"), text("x")]) as s:
        s.init()
        s.user("a")
        s.until(lambda f: f["type"] == "assistant", "tool call")
        s.ok("set_model", model="p/m2")
        s.result()
        equal([r["body"]["model"] for r in s.requests()], ["m1", "m2"])


def test_servers_wait_for_the_turn(model):
    with Session(model, [slow(500), text("done")]) as s:
        s.init()
        s.user("a")
        s.until(lambda f: f["type"] == "assistant", "tool call")
        waiting = s.ask("mcp_set_servers", servers={})
        s.ok("mcp_status")  # answered at once
        s.result()
        equal(s.response(waiting)["response"], {"added": [], "removed": [], "errors": {}})


def test_background_command_reports(model):
    call = ("Bash", {"command": "sleep 0.5; echo finished", "run_in_background": True})
    with Session(model, [tools(call), text("started"), text("noticed")], args=["--yolo"]) as s:
        s.init()
        s.user("a")
        equal(s.result()["result"], "started")
        r = s.result()
        equal((r["result"], r["origin"]), ("noticed", {"kind": "task-notification"}))
        s.end()
        s.exit(0)


def test_background_report_joins_a_turn(model):
    calls = (("Bash", {"command": "true", "run_in_background": True}), ("StubEcho", {"text": "x", "delay_ms": 1200, "fail": True}))
    with Session(model, [tools(*calls), text("done")], args=["--yolo"]) as s:
        s.init()
        s.user("a")
        equal(s.result()["result"], "done")
        check("task-notification" in json.dumps(s.requests()[1]["body"]["messages"]), "the notification came too late")


def background_turn(model, last, code):
    call = ("Bash", {"command": "sleep 0.6", "run_in_background": True})
    with Session(model, [tools(call), text("started"), last], args=["--yolo"]) as s:
        s.init()
        s.user("a")
        s.result()
        s.end()
        s.result()
        s.exit(code)


def test_failed_background_turn_sets_the_exit_code(model):
    background_turn(model, {"status": 400, "message": "bad"}, 1)


def test_good_background_turn_sets_the_exit_code(model):
    background_turn(model, text("ok"), 0)


def test_compact(model):
    with Session(model, [text("one"), text("<summary>short</summary>"), text("two")]) as s:
        s.init()
        s.user("a " * 4000)
        s.result()
        s.user("/compact", uuid=uid(1))
        equal(s.result()["is_error"], False)
        s.user("b")
        equal(s.result()["result"], "two")
        s.end()
        s.exit(0)
        equal(lifecycle(s, uid(1)), ["queued", "started", "completed"])


def test_resume(model):
    import os

    with Session(model, [text("one"), text("two")]) as first:
        first.init()
        first.user("remember the word tulip")
        session_id = first.result()["session_id"]
        first.end()
        first.exit(0)
        state = os.path.join(first.base, "state")
        with Session(model, [text("two")], args=["--resume", session_id, "--cwd", first.cwd], env={"QODERCLI_ZIG_HOME": state}) as s:
            s.init()
            s.user("which word?")
            r = s.result()
            equal((r["session_id"], r["result"]), (session_id, "two"))
            check("tulip" in json.dumps(s.requests()[0]["body"]["messages"]), "the history is gone")


def test_title_after_long_answer(model):
    """The list reads only the start and the end of the file, and shows the latest prompt."""
    import os
    import subprocess

    from harness import BINARY

    # The second prompt is in neither of them.
    with Session(model, [text("long " * 40_000)] * 2) as s:
        s.init()
        s.user("the first prompt")
        s.result()
        s.user("the second prompt")
        s.result()
        s.end()
        s.exit(0)
        env = {"PATH": os.environ["PATH"], "HOME": os.path.join(s.base, "home"), "QODER_CONFIG_DIR": os.path.join(s.base, "config"),
               "QODERCLI_ZIG_HOME": os.path.join(s.base, "state")}
        listed = subprocess.run([BINARY, "--list-sessions"], cwd=s.cwd, env=env, capture_output=True, text=True, timeout=20).stdout
        check("the second prompt" in listed and "the first prompt" not in listed, listed)
