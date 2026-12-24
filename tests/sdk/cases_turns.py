"""Queueing, interrupts, messages that join a running turn, exit codes."""

import base64
import json
import struct
import zlib

from harness import Session, check, equal, lifecycle, text, tools, uid


def sized_png(size):
    """A valid 1x1 PNG of exactly `size` bytes, padded with an ancillary chunk."""
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    head = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
    tail = chunk(b"IDAT", zlib.compress(b"\0\xff\0\0")) + chunk(b"IEND", b"")
    out = head + chunk(b"paDd", bytes(size - len(head) - len(tail) - 12)) + tail
    equal(len(out), size)
    return out


def sized_jpeg(size):
    """A JPEG with a valid container of exactly `size` bytes, padded in its scan data."""
    head = (b"\xff\xd8" + b"\xff\xc0\x00\x0b\x08\x00\x01\x00\x01\x01\x01\x11\x00"
            + b"\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00")
    out = head + b"\x11" * (size - len(head) - 2) + b"\xff\xd9"
    equal(len(out), size)
    return out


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


def test_oversized_image_keeps_session_alive(model):
    limit = (5 * 1024 * 1024 * 3) // 4  # 3,932,160 raw bytes -> 5 MiB base64
    below_b64 = base64.b64encode(sized_png(limit - 1)).decode("ascii")
    exact_b64 = base64.b64encode(sized_png(limit)).decode("ascii")
    over_b64 = base64.b64encode(sized_jpeg(limit + 1)).decode("ascii")
    equal(len(below_b64), 5 * 1024 * 1024)
    equal(len(exact_b64), 5 * 1024 * 1024)
    check(len(over_b64) > 5 * 1024 * 1024, "oversized base64 must exceed 5 MiB")
    with Session(model, [text("saw below"), text("saw exact"), text("still alive")]) as s:
        s.init()
        s.user([{"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": below_b64}},
                {"type": "text", "text": "below"}], uuid=uid(1))
        equal(s.result()["result"], "saw below")
        s.user([{"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": exact_b64}},
                {"type": "text", "text": "exact"}], uuid=uid(2))
        equal(s.result()["result"], "saw exact")
        before_inits = sum(1 for f in s.frames if f.get("type") == "system" and f.get("subtype") == "init")
        s.user([{"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": over_b64}},
                {"type": "text", "text": "too big"}], uuid=uid(3))
        r = s.result()
        equal((r["is_error"], r["terminal_reason"], r["error_code"]), (True, "image_processing_failed", "IMAGE_PROCESSING_FAILED"))
        after_inits = sum(1 for f in s.frames if f.get("type") == "system" and f.get("subtype") == "init")
        equal(after_inits, before_inits, "rejected image must not emit an extra system/init frame")
        msg = " ".join(r["errors"])
        for piece in ("3,932,161 bytes", "3,932,160 raw bytes", "5 MiB base64", "sips -Z 2000", "ImageMagick"):
            check(piece in msg, "missing %r in %r" % (piece, msg))
        # The SDK session must keep running and answer later messages.
        s.user("after oversized", uuid=uid(4))
        equal(s.result()["result"], "still alive")
        s.end()
        s.exit(0)
        equal(lifecycle(s, uid(1)), ["queued", "started", "completed"])
        equal(lifecycle(s, uid(2)), ["queued", "started", "completed"])
        equal(lifecycle(s, uid(3)), ["queued", "started", "cancelled"])
        equal(lifecycle(s, uid(4)), ["queued", "started", "completed"])
        equal(len(s.requests()), 3)


def test_stream_json_oversized_image_keeps_running(model):
    limit = (5 * 1024 * 1024 * 3) // 4  # 3,932,160 raw bytes -> 5 MiB base64
    over_b64 = base64.b64encode(sized_jpeg(limit + 1)).decode("ascii")
    with Session(model, [text("kept going")], sdk=False) as s:
        s.user([{"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": over_b64}}])
        r1 = s.result()
        equal((r1["is_error"], r1["terminal_reason"], r1["error_code"]), (True, "image_processing_failed", "IMAGE_PROCESSING_FAILED"))
        msg = " ".join(r1["errors"])
        for piece in ("3,932,161 bytes", "3,932,160 raw bytes", "5 MiB base64", "sips -Z 2000", "ImageMagick"):
            check(piece in msg, "missing %r in %r" % (piece, msg))
        s.user("still here")
        r2 = s.result()
        equal((r2["is_error"], r2["result"]), (False, "kept going"))
        s.end()
        s.exit(1)
        equal(len(s.requests()), 1)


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


def test_malformed_tool_use_retry_and_exhaustion(model):
    """SDK sessions retry malformed tool_use stops once (text, thinking, empty), fail with code 500 on exhaustion, and stay alive."""
    script = [
        text("let me look", finish_reason="tool_calls"),
        text("recovered"),
        {"thinking": "hmm", "finish_reason": "tool_calls"},
        text("recovered thinking"),
        text("", finish_reason="tool_calls"),
        text("recovered empty"),
        text("broken 1", finish_reason="tool_calls"),
        text("broken 2", finish_reason="tool_calls"),
        text("still alive"),
    ]
    with Session(model, script) as s:
        s.init()
        for idx, (prompt, want) in enumerate([
            ("first", "recovered"),
            ("second", "recovered thinking"),
            ("third", "recovered empty"),
        ], start=1):
            s.user(prompt, uuid=uid(idx))
            r = s.result()
            equal((r["is_error"], r["subtype"], r["num_turns"], r["result"], r["stop_reason"]),
                  (False, "success", 2, want, "end_turn"))
        s.user("fourth", uuid=uid(4))
        r4 = s.result()
        equal((r4["is_error"], r4["subtype"], r4["num_turns"], r4["stop_reason"], r4["error_code"], r4["errors"]),
              (True, "error_during_execution", 2, "tool_use", 500,
               ["The model's tool call could not be parsed (retry also failed)."]))
        check("terminal_reason" not in r4, r4)
        s.user("fifth", uuid=uid(5))
        r5 = s.result()
        equal((r5["is_error"], r5["result"]), (False, "still alive"))
        s.end()
        s.exit(0)
        for idx in (1, 2, 3, 5):
            equal(lifecycle(s, uid(idx)), ["queued", "started", "completed"])
        equal(lifecycle(s, uid(4)), ["queued", "started", "cancelled"])
        equal(len(s.requests()), 9)
