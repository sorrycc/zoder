"""Initialization, unsupported requests, broken input, end of input, signals."""

import json
import os
import signal
import time

from harness import Session, check, equal, text, tools, uid

UNSUPPORTED = """
background_tasks account_info get_usage_info get_byok_config list_byok_configs create_byok_config update_byok_config
delete_byok_config check_byok_config validate_byok_model apply_flag_settings get_settings set_proxy set_http_proxy
set_context_window set_max_thinking_tokens add_directories seed_read_state get_context_usage rewind rewind_files
generate_session_title side_question set_plan_mode
get_plan_mode reload_plugins list_plugins reload_skills get_skills_dialog flush_memory refresh_memory
flush_skill_evolution enable_remote_projection disable_remote_projection channel_enable something_new
""".split()


def test_initialize(model):
    with Session(model) as s:
        r = s.init()
        kinds = [f["type"] for f in s.frames]
        equal(kinds, ["system", "control_response"], "init frame before the reply")
        equal(s.frames[0]["capabilities"], r["capabilities"], "capabilities")
        equal(
            r["capabilities"],
            [
                "interrupt_receipt_v1",
                "interrupt_cancel_queued_v1",
                "msg_lifecycle_v1",
                "goal_v1",
                "goal_max_turns_v1",
                "goal_max_turns_unlimited_v1",
                "goal_resume_v1",
            ],
        )
        equal(r["account"], {})
        equal([m["value"] for m in r["models"]], ["p/m1", "p/m2"])
        equal([m["isDefault"] for m in r["models"]], [True, False])
        equal(r["pid"], s.process.pid)
        check("test-key-1" not in json.dumps(s.frames), "the key leaked")
        equal(s.error("initialize"), "Already initialized")
        s.end()
        s.exit(0)


def test_initialize_options(model):
    with Session(model, [text("hi")], args=["--system-prompt", "old"]) as s:
        r = s.init(systemPrompt="new prompt", appendSystemPrompt="and more", model="p/m2", permissionMode="acceptEdits",
                   includePartialMessages=True, skills=[], promptSuggestions=True, unknownField={"a": 1}, memory=None)
        equal(r["permissionMode"], "acceptEdits")
        s.user("hello")
        s.until(lambda f: f["type"] == "stream_event", "partial message")
        s.result()
        body = s.requests()[0]["body"]
        equal(body["model"], "m2")
        system = json.dumps(body["messages"][0])
        check("new prompt" in system and "and more" in system and "old" not in system, system)


def refused(model, message, **fields):
    with Session(model) as s:
        equal(s.error("initialize", **fields), message)
        r = s.result()
        equal((r["subtype"], r["is_error"], r["errors"]), ("error_during_execution", True, [message]))
        s.exit(1)


def test_initialize_refuses_an_agent_that_cannot_be_applied(model):
    with Session(model, args=["--agent", "a"]) as s:
        message = 'Could not apply model "gone/m" for session agent "a".'
        equal(s.error("initialize", agents={"a": {"description": "d", "prompt": "p", "model": "gone/m"}}), message)
        equal(s.result()["errors"], [message])
        s.exit(1)


def test_initialize_refuses_skills(model):
    refused(model, "invalid skills allowlist", skills=[1])


def test_initialize_refuses_checkpoints(model):
    refused(model, "File checkpointing is not supported by headless qodercli", enableFileCheckpointing=True)


def test_initialize_refuses_memory(model):
    refused(model, "Unsupported initialize option: memory", memory={"enabled": True})


def test_initialize_plan_mode(model):
    with Session(model) as s:
        r = s.init(permissionMode="plan")
        equal(r["permissionMode"], "plan")
        equal(s.frames[0]["permissionMode"], "plan")
        check("EnterPlanMode" in s.frames[0]["tools"] and "ExitPlanMode" in s.frames[0]["tools"], s.frames[0]["tools"])
        s.end()
        s.exit(0)


def test_initialize_refuses_auto_mode(model):
    refused(model, 'Permission mode "auto" is not supported by headless qodercli', permissionMode="auto")


def test_message_before_initialize(model):
    with Session(model) as s:
        s.user("hi")
        r = s.result()
        equal(r["terminal_reason"], "initialize_required")
        equal(r["errors"], ["initialize_required: user message received before successful initialize"])
        s.exit(1)


def test_requests_wait_for_initialize(model):
    with Session(model) as s:
        early = s.ask("get_models")
        dropped = s.ask("mcp_status")
        s.send({"type": "control_cancel_request", "request_id": dropped})
        s.quiet(lambda f: True, "frame before initialize")
        s.init()
        equal(len(s.response(early)["response"]["models"]), 2)
        s.quiet(lambda f: f["type"] == "control_response", "reply to a canceled request")


def test_unsupported(model):
    with Session(model) as s:
        s.init()
        for name in UNSUPPORTED:
            begin = time.monotonic()
            equal(s.error(name), 'Unsupported control request type: "%s"' % name)
            check(time.monotonic() - begin < 1, name + " took too long")
        long = "x" * 200
        equal(s.error(long), 'Unsupported control request type: "%s"' % long[:128])


def test_malformed_requests(model):
    with Session(model) as s:
        s.init()
        s.send({"type": "control_request", "request_id": "bad"})
        equal(s.response("bad")["error"], "Malformed control request")
        for line in ("", "[]", '{"type":"nope"}', '{"type":"keep_alive"}', '{"type":"control_response"}', '{"type":"user"}'):
            s.raw(line + "\n")
        s.send({"type": "control_request", "requestId": "alias", "request": {"type": "get_models"}})
        equal(s.response("alias")["subtype"], "success")


def test_settings_requests(model):
    with Session(model) as s:
        s.init()
        equal(s.error("set_model"), "missing model")
        equal(s.error("set_model", model=None), "missing model")
        equal(s.error("set_model", model="p/none"), "Unknown model: p/none")
        equal(s.ok("set_model", model="p/m2"), None)
        equal([m["isDefault"] for m in s.ok("get_models")["models"]], [False, True])
        equal(s.error("set_permission_mode"), "missing mode")
        equal(s.error("set_permission_mode", mode="zzz"), "unknown permission_mode: zzz")
        equal(s.error("set_permission_mode", mode="auto"), 'Permission mode "auto" is not supported by headless qodercli')
        for mode in ("default", "acceptEdits", "plan", "bypassPermissions", "dontAsk"):
            equal(s.ok("set_permission_mode", mode=mode), None)
        check("Don't ask" in s.error("set_permission_mode", mode="plan"), "dontAsk blocks plan")
        equal(s.ok("set_permission_mode", mode="default"), None)
        equal(s.error("stop_task"), "missing task_id")
        equal(s.ok("stop_task", task_id="gone"), None)
        equal(s.ok("mcp_status"), {"servers": []})
        equal(s.error("mcp_set_servers"), "`servers` must be an object keyed by server name")
        equal(s.ok("mcp_set_servers", servers={"a": {"type": "sdk"}, "b": {"command": "x"}, "c": 1}),
              {"added": [], "removed": [], "errors": {"b": "spawn x ENOENT", "c": "Config must be an object"}})


def test_bypass_disabled_by_settings(model):
    with Session(model, settings={"security": {"disableYoloMode": True}}) as s:
        s.init()
        equal(s.error("set_permission_mode", mode="bypassPermissions"), "Bypass permissions mode is disabled by settings.")


def test_plan_disabled_by_settings(model):
    with Session(model, settings={"general": {"plan": {"enabled": False}}}) as s:
        s.init()
        equal(s.error("set_permission_mode", mode="plan"), "Plan mode is disabled.")
        check("EnterPlanMode" not in s.frames[0]["tools"] and "ExitPlanMode" not in s.frames[0]["tools"], s.frames[0]["tools"])


def test_end_session(model):
    with Session(model, [text("x", hang=10)]) as s:
        s.init()
        s.user("one", uuid=uid(1))
        s.until(lambda f: f["type"] == "command_lifecycle" and f["state"] == "started", "start")
        s.user("two", uuid=uid(2))
        s.until(lambda f: f["type"] == "command_lifecycle" and f["command_uuid"] == uid(2), "queued")
        equal(s.ok("end_session"), None)
        equal(s.result()["errors"], ["Operation aborted"])
        s.until(lambda f: f["type"] == "command_lifecycle" and f["state"] == "discarded", "discarded message")
        s.exit(1, 5)


def test_unsupported_flags(model):
    for flags in (["--plugin-dir", "x"], ["--session-mirror"]):
        with Session(model, args=flags) as s:
            s.exit(1)
            equal(s.stderr(), "Error: %s is not supported by headless qodercli.\n" % flags[0])


def test_empty_input(model):
    with Session(model) as s:
        s.end()
        s.exit(0)


def test_last_line_without_break(model):
    with Session(model) as s:
        s.raw(json.dumps({"type": "control_request", "request_id": "1", "request": {"subtype": "initialize"}}))
        s.end()
        s.exit(0)
        equal(s.frames[-1]["response"]["subtype"], "success")


def test_broken_line(model):
    with Session(model, [text("x", hang=10)]) as s:
        s.init()
        s.user("one")
        s.until(lambda f: f["type"] == "system", "turn")
        s.raw('{"secret": \n')
        r = s.result()
        equal(r["errors"], ["API Error: invalid_stream_json: stream-json input line 3 (11 chars)"])
        s.exit(1, 5)
        equal(len([f for f in s.frames if f["type"] == "result"]), 1)
        check("secret" not in json.dumps(s.frames) + s.stderr(), "the line leaked")


def test_line_over_the_limit(model):
    with Session(model) as s:
        s.init()
        chunk = b"x" * (1 << 20)
        try:
            for _ in range(66):
                s.raw(chunk)
        except BrokenPipeError:
            pass
        check("invalid_stream_json" in s.result()["errors"][0], "error")
        s.exit(1)


def test_input_ends_while_messages_wait(model):
    with Session(model, [text("one", delay=0.3), text("two")]) as s:
        s.init()
        s.user("a")
        s.user("b")
        s.end()
        equal(s.result()["result"], "one")
        equal(s.result()["result"], "two")
        s.exit(0)


def test_signals(model):
    for number, code in ((signal.SIGTERM, 143), (signal.SIGINT, 130), (signal.SIGHUP, 129)):
        with Session(model, [tools(("Bash", {"command": "sleep 30 & sleep 30"}))], args=["--yolo"]) as s:
            s.init()
            s.user("go")
            s.until(lambda f: f["type"] == "assistant", "tool call")
            time.sleep(0.3)
            begin = time.monotonic()
            os.kill(s.process.pid, number)
            s.exit(code, 4)
            check(time.monotonic() - begin < 4, "took too long to stop")
            left = os.popen("pgrep -f 'sleep 30'; true").read().split()
            mine = [p for p in left if os.path.realpath("/") and working_directory(p) == s.cwd]
            equal(mine, [], "processes left behind")


def working_directory(pid):
    out = os.popen("lsof -a -p %s -d cwd -Fn 2>/dev/null" % pid).read()
    return next((line[1:] for line in out.splitlines() if line.startswith("n")), "")


def test_signal_while_idle(model):
    for number, code in ((signal.SIGTERM, 143), (signal.SIGHUP, 129)):
        with Session(model) as s:
            s.init()
            os.kill(s.process.pid, number)
            s.exit(code, 4)


def test_reader_leaves(model):
    with Session(model, [text("one"), text("two")], reader=False) as s:
        s.ask("initialize")
        while json.loads(s.process.stdout.readline())["type"] != "control_response":
            pass
        s.process.stdout.close()
        s.user("a")
        equal(s.process.wait(10), 0)


def test_scripts_keep_the_plain_session(model):
    """Without an SDK, headless stream-json handles its 4 control subtypes and rejects initialize."""
    with Session(model, [text("one"), text("two")], sdk=False) as s:
        s.send({"type": "control_request", "request_id": "1", "request": {"subtype": "initialize"}})
        s.user("a")
        s.user("b")
        s.end()
        s.exit(0)
        equal([f["type"] for f in s.frames if f.get("subtype") != "hook_diagnostics"], ["control_response"] + ["system", "assistant", "result"] * 2)
        equal(s.frames[0]["response"]["error_code"], "unsupported_request")
        init_frame = next(f for f in s.frames if f.get("subtype") == "init")
        equal(init_frame["capabilities"], ["interrupt_receipt_v1", "interrupt_cancel_queued_v1"])


def test_commands_do_not_see_account_credentials(model):
    secret = {"QODER_SDK_AUTH_PAYLOAD_FILE": "/x/secret-a", "QODER_PERSONAL_ACCESS_TOKEN": "secret-b", "QODER_SERVICE_ACCOUNT_KEY": "secret-c", "OTHER": "visible"}
    with Session(model, [tools(("Bash", {"command": "env"})), text("done")], args=["--yolo"], env=secret) as s:
        s.init()
        s.user("go")
        shown = s.tool_result()["content"]
        check("OTHER=visible" in shown and "secret-" not in shown, shown)
