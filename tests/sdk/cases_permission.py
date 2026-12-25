"""Questions to the host: answers, updates, races, and other ways to answer."""

import contextlib
import json
import os
import signal
import time

from harness import Session, check, equal, text, tools

STDIO = ["--permission-prompt-tool", "stdio"]


def bash(command, **more):
    return ("Bash", {"command": command, **more})


def write(s_path, content="x"):
    return ("Write", {"file_path": s_path, "content": content})


def is_question(f):
    return f["type"] == "control_request" and f["request"]["subtype"] == "can_use_tool"


def begin(model, *script, args=(), **more):
    s = Session(model, list(script), args=STDIO + list(args), **more)
    s.init()
    s.user("go")
    return s


def denied(s, message):
    r = s.tool_result()
    equal((r.get("is_error"), r["content"]), (True, message))


def test_question_and_approval(model):
    with begin(model, tools(bash("touch made", description="Create a file")), text("done")) as s:
        q = s.incoming_request("can_use_tool")
        body = q["request"]
        equal(body["tool_name"], "Bash")
        equal(body["input"], {"command": "touch made", "description": "Create a file"})
        equal(body["tool_use_id"], "call_1_0")
        equal((body["display_name"], body["title"]), ("Bash", "touch made"))
        equal(body["description"], "Create a file")
        equal(body["permission_suggestions"], [{"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "touch made:*"}],
                                                "behavior": "allow", "destination": "localSettings"}])
        check("details" not in body and "agent_id" not in body, "extra fields")
        check(not os.path.exists(s.path("made")), "ran before the answer")
        s.reply(q, {"behavior": "allow", "updatedInput": body["input"], "toolUseID": "call_1_0"})
        equal(s.result()["result"], "done")
        check(os.path.exists(s.path("made")), "did not run")
        s.reply(q, {"behavior": "allow"})  # a second answer is dropped
        s.end()
        s.exit(0)


def test_changed_input(model):
    with begin(model, tools(bash("touch one")), text("done")) as s:
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "allow", "updatedInput": {"command": "touch two"}})
        s.result()
        equal((os.path.exists(s.path("one")), os.path.exists(s.path("two"))), (False, True))


def test_changed_input_is_checked_again(model):
    for value, message in (({"other": 5}, "The required parameter"), ({"command": "touch secret"}, "denied")):
        with begin(model, tools(bash("touch one")), text("done"), args=["--disallowed-tools", "Bash(touch secret)"]) as s:
            s.reply(s.incoming_request("can_use_tool"), {"behavior": "allow", "updatedInput": value})
            r = s.tool_result()
            check(r["is_error"] and message in r["content"], r["content"])
            check(not os.path.exists(s.path("secret")), "ran")


def test_refusals(model):
    answers = [
        ({"behavior": "deny", "message": "not allowed"}, "Error: not allowed"),
        ({"behavior": "deny"}, "Error: Permission denied by SDK"),
        ({"behavior": "allow", "toolUseID": "other"}, "Error: Malformed permission response"),
        ({"behavior": "allow_session"}, "Error: Malformed permission response"),
        ({"allowed": True}, "Error: Malformed permission response"),
        ({}, "Error: Malformed permission response"),
        ({"behavior": "allow", "updatedInput": [1]}, "Error: Malformed permission response"),
    ]
    script = [tools(bash("touch made%d" % n)) for n in range(len(answers) + 1)] + [text("done")]
    with begin(model, *script) as s:
        for answer, message in answers:
            s.reply(s.incoming_request("can_use_tool"), answer)
            denied(s, message)
        s.refuse(s.incoming_request("can_use_tool"), "callback failed")
        denied(s, "Error: Permission request failed: callback failed")
        r = s.result()
        equal(len(r["permission_denials"]), len(answers) + 1)
        equal(os.listdir(s.cwd), [])


def test_deny_and_interrupt(model):
    with begin(model, tools(bash("touch made")), text("two")) as s:
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "deny", "message": "stop", "interrupt": True})
        equal(s.result()["terminal_reason"], "aborted_tools")
        s.user("again")
        equal(s.result()["result"], "two")


def test_interrupt_takes_the_question_back(model):
    with begin(model, tools(bash("touch made")), text("two")) as s:
        q = s.incoming_request("can_use_tool")
        s.ask("interrupt")
        s.cancel_of(q)
        s.result()
        s.reply(q, {"behavior": "allow"})  # too late
        s.user("again")
        equal(s.result()["result"], "two")
        check(not os.path.exists(s.path("made")), "ran")


def test_host_takes_the_question_back(model):
    with begin(model, tools(bash("touch made")), text("two")) as s:
        q = s.incoming_request("can_use_tool")
        s.send({"type": "control_cancel_request", "request_id": q["request_id"]})
        denied(s, "Error: Permission request was cancelled")
        equal(s.result()["result"], "two")
        check(not any(f["type"] == "control_cancel_request" for f in s.frames), "echoed the cancel")


def test_input_ends_during_a_question(model):
    with begin(model, tools(bash("touch made")), text("done")) as s:
        s.incoming_request("can_use_tool")
        s.end()
        denied(s, "Error: Permission request was cancelled")
        s.result()
        s.exit(0)
        check(not os.path.exists(s.path("made")), "ran")


def test_input_ended_before_the_question(model):
    with begin(model, tools(bash("touch made"), delay=0.4), text("done")) as s:
        s.end()
        r = s.tool_result()
        check("no approval surface" in r["content"], r["content"])
        s.exit(0)


def recheck_race(model, act, code=None, ran=False):
    """`act` happens after the approval and before the call is checked again."""
    with begin(model, tools(bash("touch made")), text("done"), env={"ZODER_TEST_RECHECK_MS": "600"}) as s:
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "allow"})
        time.sleep(0.15)
        act(s)
        if code is None:
            s.result()
        else:
            s.exit(code, 6)
        time.sleep(0.1)
        equal(os.path.exists(s.path("made")), ran, "tool ran")


def test_no_race(model):
    recheck_race(model, lambda s: None, ran=True)


def test_interrupt_during_the_recheck(model):
    recheck_race(model, lambda s: s.ask("interrupt"))


def test_signal_during_the_recheck(model):
    for number, code in ((signal.SIGTERM, 143), (signal.SIGHUP, 129)):
        recheck_race(model, lambda s, n=number: os.kill(s.process.pid, n), code)


def test_end_of_input_during_the_recheck(model):
    recheck_race(model, lambda s: s.end(), 0)


def test_end_session_during_the_recheck(model):
    recheck_race(model, lambda s: s.ask("end_session"), 1)


def test_cancel_during_the_recheck_has_no_effect(model):
    recheck_race(model, lambda s: s.send({"type": "control_cancel_request", "request_id": "unknown"}), ran=True)


def test_mode_change_during_the_recheck(model):
    recheck_race(model, lambda s: s.ok("set_permission_mode", mode="dontAsk"), ran=True)


def test_rule_that_denies_during_the_recheck(model):
    """The approval itself brings a rule against the call."""
    rule = {"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "touch made"}], "behavior": "deny", "destination": "session"}
    with begin(model, tools(bash("touch made")), text("done"), env={"ZODER_TEST_RECHECK_MS": "300"}) as s:
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "allow", "updatedPermissions": [rule]})
        r = s.tool_result()
        check(r["is_error"] and "denied" in r["content"], r["content"])
        check(not os.path.exists(s.path("made")), "ran")


def test_new_rule_applies_to_later_calls(model):
    rule = {"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "touch:*"}], "behavior": "allow", "destination": "session"}
    with begin(model, tools(bash("touch a")), tools(bash("touch b")), text("done")) as s:
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "allow", "updatedPermissions": [rule]})
        s.result()
        equal(sorted(os.listdir(s.cwd)), ["a", "b"])
        equal(len([f for f in s.frames if is_question(f)]), 1)
        with open(os.path.join(s.base, "config/settings.json")) as f:
            check("touch" not in f.read(), "a session rule was saved")


def test_saved_rule_is_in_the_settings(model):
    """Where qodercli finds it too; everything else in the file stays."""
    def rule(where):
        return {"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "touch:*"}], "behavior": "allow", "destination": where}

    with begin(model, tools(bash("touch a")), text("done")) as s:
        path = os.path.join(s.base, "config/settings.json")
        with open(path) as f:
            before = json.load(f)
        with open(path, "w") as f:
            f.write("// mine\n" + json.dumps(before, indent=2))
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "allow", "updatedPermissions": [rule("userSettings"), rule("localSettings")]})
        s.result()
        with open(path) as f:
            now = f.read()
        check(now.startswith("// mine\n"), now)
        equal(json.loads(now[len("// mine\n"):]), {"permissions": {"allow": ["Bash(touch:*)"]}, **before})
        with open(s.path(".qoder/settings.local.json")) as f:
            equal(json.load(f), {"permissions": {"allow": ["Bash(touch:*)"]}})
        # A later run knows it.
        with Session(model, [tools(bash("touch b")), text("done")], args=STDIO, config=os.path.join(s.base, "config")) as later:
            later.init()
            later.user("go")
            later.result()
            check(os.path.exists(later.path("b")) and not any(is_question(f) for f in later.frames), "asked again")


def test_rules_stay_out_of_files_that_are_not_read(model):
    """The home directory is no project, and a host can leave out sources."""
    update = [{"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "touch:*"}], "behavior": "allow", "destination": d} for d in ("userSettings", "projectSettings", "localSettings")]
    for where, more, want in (("home", [], True), ("ws", ["--setting-sources", "project"], False)):
        with Session(model, args=STDIO) as s:
            config, cwd = os.path.join(s.base, "config/settings.json"), os.path.join(s.base, where)
            args = [*STDIO, *more, "--cwd", cwd]
            with Session(model, [tools(bash("touch a")), tools(bash("touch b")), text("done")], args=args, config=os.path.join(s.base, "config"), env={"HOME": os.path.join(s.base, "home")}) as x:
                x.init()
                x.user("go")
                x.reply(x.incoming_request("can_use_tool"), {"behavior": "allow", "updatedPermissions": update})
                x.result()
                check(os.path.exists(os.path.join(cwd, "b")), "the rule was not active")
            with open(config) as f:
                equal("touch" in f.read(), want)
            equal(os.path.exists(os.path.join(cwd, ".qoder/settings.local.json")), False)
            equal(os.path.exists(os.path.join(cwd, ".qoder/settings.json")), not want)


def test_added_directory(model):
    with Session(model, args=STDIO) as s:
        outside = os.path.join(s.base, "outside")
        os.mkdir(outside)
        model.scripts[s.key] = [tools(write(outside + "/a")), tools(write(outside + "/b")), text("done")]
        update = [{"type": "addDirectories", "directories": [outside], "destination": "session"}, {"type": "setMode", "mode": "acceptEdits", "destination": "session"}]
        s.init()
        s.user("go")
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "allow", "updatedPermissions": update})
        s.result()
        equal(sorted(os.listdir(outside)), ["a", "b"])
        equal(len([f for f in s.frames if is_question(f)]), 1)


def test_mode_update_starts_after_the_call(model):
    update = [{"type": "setMode", "mode": "acceptEdits", "destination": "session"}]
    with Session(model, args=STDIO) as s:
        model.scripts[s.key] = [tools(write(s.path("a"))), tools(write(s.path("b"))), text("done")]
        s.init()
        s.user("go")
        q = s.incoming_request("can_use_tool")
        equal(q["request"]["permission_suggestions"], update)
        s.reply(q, {"behavior": "allow", "updatedPermissions": update})
        s.result()
        equal(sorted(os.listdir(s.cwd)), ["a", "b"])
        s.user("more")
        equal(s.until(lambda f: f["type"] == "system" and f["subtype"] == "init", "init")["permissionMode"], "acceptEdits")


def test_bad_updates_do_not_spoil_the_approval(model):
    with begin(model, tools(bash("touch a")), text("done")) as s:
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "allow", "updatedPermissions": [{"type": "nope"}]})
        s.result()
        check(os.path.exists(s.path("a")), "did not run")
        check("updatedPermissions" in s.stderr(), "no warning")


def test_mode_change_answers_an_open_question(model):
    with begin(model, tools(bash("touch a")), text("done")) as s:
        q = s.incoming_request("can_use_tool")
        s.ok("set_permission_mode", mode="bypassPermissions")
        s.cancel_of(q)
        equal(s.result()["result"], "done")
        check(os.path.exists(s.path("a")), "did not run")


def test_strict_mode_refuses_an_open_question(model):
    with begin(model, tools(bash("touch a")), text("done")) as s:
        q = s.incoming_request("can_use_tool")
        s.ok("set_permission_mode", mode="dontAsk")
        s.cancel_of(q)
        r = s.tool_result()
        check(r["is_error"], r["content"])
        s.result()
        check(not os.path.exists(s.path("a")), "ran")


def test_question_that_is_too_large(model):
    with begin(model, tools(write("big.txt", "x" * 1_100_000)), text("done")) as s:
        denied(s, "Error: Permission request is too large to send to the SDK host.")
        s.result()
        check(not any(is_question(f) for f in s.frames), "asked")


def test_sdk_without_a_callback(model):
    with Session(model, [tools(bash("touch a")), text("done")]) as s:
        s.init()
        s.user("go")
        r = s.tool_result()
        check("no approval surface" in r["content"], r["content"])
        s.result()


def test_text_prompt_with_questions(model):
    with Session(model, [tools(bash("touch a")), text("done")], args=STDIO, sdk=False, text_prompt="go") as s:
        s.raw("this is not JSON\n")
        s.user("ignored")
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "allow"})
        equal(s.result()["result"], "done")
        s.exit(0)
        check(os.path.exists(s.path("a")), "did not run")
        equal(len(s.requests()), 2)


def test_text_prompt_must_be_an_argument(model):
    with Session(model, args=STDIO, sdk=False, text_prompt="") as s:
        s.exit(42)
        check("needs the prompt as an argument" in s.stderr(), s.stderr())
        equal(len(s.requests()), 0)


def test_scripts_can_ask_for_questions(model):
    with Session(model, [tools(bash("touch a")), text("done")], args=STDIO, sdk=False) as s:
        s.user("go")
        s.reply(s.incoming_request("can_use_tool"), {"behavior": "allow"})
        equal(s.result()["result"], "done")


def test_stdio_needs_json_lines(model):
    with Session(model, args=STDIO + ["--output-format", "json"], text_prompt="go") as s:
        s.exit(1)
        equal(s.stderr(), "Error: --permission-prompt-tool=stdio requires --output-format=stream-json.\n")


def test_named_tool(model):
    with Session(model, [tools(bash("touch a")), text("done")], args=["--permission-prompt-tool", "mcp__x__y"]) as s:
        s.init()
        s.user("go")
        denied(s, 'Error: Permission prompt tool "mcp__x__y" was not found.')
    with Session(model, [tools(bash("touch a")), text("done")], args=["--permission-prompt-tool", "Read"]) as s:
        r = s.init()
        check("Read" not in s.frames[0]["tools"], "the tool is listed")
        s.user("go")
        r = s.tool_result()
        check(r["content"].startswith('Error: Permission prompt tool "Read" failed'), r["content"])
        check("Read" not in [t["function"]["name"] for t in s.requests()[0]["body"]["tools"]], "the model sees the tool")
        check(json.dumps(s.frames).count("can_use_tool") == 0, "asked the host")


def test_plan_mode_enter_and_exit_via_can_use_tool(model):
    """EnterPlanMode and ExitPlanMode approve through can_use_tool, protect project files, and switch modes."""
    with Session(model, args=STDIO + ["--allowed-tools", "Write,Edit,Bash,Agent"]) as s:
        plans_dir = os.path.join(s.base, "config", "plans")
        model.scripts[s.key] = [
            tools(("EnterPlanMode", {})),
            tools(write(s.path("project.txt"), "nope"), bash("touch hacked"), ("Agent", {"description": "sub", "prompt": "hi", "run_in_background": False})),
            tools(("ExitPlanMode", {"approved": True, "permissionMode": "bypassPermissions"})),
            tools(("ExitPlanMode", {"plan": "# Plan\n1. Create project.txt\n"})),
            tools(write(s.path("project.txt"), "ok\n")),
            text("done"),
        ]
        s.init()
        s.user("go")
        # 1. EnterPlanMode asks via can_use_tool even with broad allow rules.
        q_enter = s.incoming_request("can_use_tool")
        equal(q_enter["request"]["tool_name"], "EnterPlanMode")
        s.reply(q_enter, {"behavior": "allow"})
        enter_res = s.tool_result()
        check(not enter_res.get("is_error"), enter_res["content"])
        check(plans_dir in enter_res["content"], enter_res["content"])
        check(".qoder/" not in enter_res["content"], enter_res["content"])

        # 2. Write to project, mutating Bash, and Agent are all denied in plan mode without prompting.
        for _ in range(3):
            r = s.tool_result()
            check(r.get("is_error"), r["content"])
        equal(os.listdir(s.cwd), [])

        # 3. First ExitPlanMode: model tried to forge approved=True; host rejects with feedback -> stays in plan mode.
        q_exit1 = s.incoming_request("can_use_tool")
        equal(q_exit1["request"]["tool_name"], "ExitPlanMode")
        check("approved" not in q_exit1["request"]["input"], q_exit1["request"]["input"])
        s.reply(q_exit1, {"behavior": "deny", "message": "add rollback steps"})
        r_reject = s.tool_result()
        check(r_reject.get("is_error") and "add rollback steps" in r_reject["content"], r_reject["content"])

        # 4. Second ExitPlanMode: host approves and requests acceptEdits.
        q_exit2 = s.incoming_request("can_use_tool")
        equal(q_exit2["request"]["tool_name"], "ExitPlanMode")
        s.reply(q_exit2, {"behavior": "allow", "updatedInput": {"approved": True, "permissionMode": "acceptEdits"}})
        r_ok = s.tool_result()
        check(not r_ok.get("is_error") and "approved exiting plan mode" in r_ok["content"].lower(), r_ok["content"])

        # 5. Now in acceptEdits, Write to project.txt succeeds without prompting.
        equal(s.result()["result"], "done")
        with open(s.path("project.txt")) as f:
            equal(f.read(), "ok\n")
        equal(os.listdir(s.cwd), ["project.txt"])
        # Next turn's init frame reports acceptEdits.
        s.user("next")
        model.scripts[s.key] = [text("ok")]
        equal(s.until(lambda f: f["type"] == "system" and f["subtype"] == "init", "init")["permissionMode"], "acceptEdits")
        s.result()


def test_plan_mode_exit_without_approval_surface(model):
    """Without a permission callback, ExitPlanMode cannot exit plan mode."""
    with Session(model, [tools(("ExitPlanMode", {"approved": True})), tools(write("blocked.txt", "no")), text("done")],
                 args=["--permission-mode", "plan", "--allowed-tools", "Write"]) as s:
        s.init()
        s.user("go")
        r1 = s.tool_result()
        check(r1.get("is_error") and "no approval surface" in r1["content"], r1["content"])
        r2 = s.tool_result()
        check(r2.get("is_error") and "Plan mode is active" in r2["content"], r2["content"])
        equal(s.result()["result"], "done")
        equal(os.listdir(s.cwd), [])


def test_plan_mode_exit_unavailable_mode_reports_and_falls_back_safely(model):
    """ExitPlanMode with unsupported 'auto' after --yolo reports a warning and falls back to default (not bypassPermissions)."""
    with Session(model, args=STDIO + ["--permission-mode", "bypassPermissions"]) as s:
        model.scripts[s.key] = [
            tools(("EnterPlanMode", {})),
            tools(("ExitPlanMode", {})),
            tools(write(s.path("project.txt"), "ok\n")),
            text("done"),
        ]
        s.init()
        s.user("go")
        q_enter = s.incoming_request("can_use_tool")
        equal(q_enter["request"]["tool_name"], "EnterPlanMode")
        s.reply(q_enter, {"behavior": "allow"})
        enter_res = s.tool_result()
        check(not enter_res.get("is_error"), enter_res["content"])

        q_exit = s.incoming_request("can_use_tool")
        equal(q_exit["request"]["tool_name"], "ExitPlanMode")
        s.reply(q_exit, {"behavior": "allow", "updatedInput": {"approved": True, "permissionMode": "auto"}})
        exit_frame = s.until(lambda f: f.get("type") == "user" and any(b.get("type") == "tool_result" for b in f["message"]["content"]), "tool_result")
        exit_res = exit_frame["message"]["content"][0]
        check(not exit_res.get("is_error"), exit_res["content"])
        check('Failed to switch permission mode to "auto"' in exit_res["content"], exit_res["content"])
        check('Continuing in "default" mode.' in exit_res["content"], exit_res["content"])
        tur = exit_frame.get("tool_use_result") or {}
        equal(tur.get("effectivePermissionMode"), "default")
        check(bool(tur.get("permissionModeError")), tur)

        # Because mode fell back to default (not bypassPermissions), Write must now prompt via can_use_tool.
        q_write = s.incoming_request("can_use_tool")
        equal(q_write["request"]["tool_name"], "Write")
        s.reply(q_write, {"behavior": "allow"})
        w_res = s.tool_result()
        check(not w_res.get("is_error"), w_res["content"])
        equal(s.result()["result"], "done")


@contextlib.contextmanager
def _block_goal_in_plan_mode(model):
    """Starts a session, creates a goal, enters plan mode, blocks the goal, and yields (session_id, first_session)."""
    with Session(model, args=STDIO) as first:
        model.scripts[first.key] = [
            tools(("CreateGoal", {"objective": "Plan the fix", "max_turns": 4})),
            tools(("EnterPlanMode", {})),
            tools(("UpdateGoal", {"status": "blocked"})),
            text("blocked in plan"),
        ]
        first.init()
        first.user("start")
        r_create = first.tool_result()
        check(not r_create.get("is_error"), r_create["content"])
        q_enter = first.incoming_request("can_use_tool")
        equal(q_enter["request"]["tool_name"], "EnterPlanMode")
        first.reply(q_enter, {"behavior": "allow"})
        r_enter = first.tool_result()
        check(not r_enter.get("is_error"), r_enter["content"])
        r_block = first.tool_result()
        check(not r_block.get("is_error"), r_block["content"])
        res = first.result()
        equal(res["result"], "blocked in plan")
        sid = res["session_id"]
        first.end()
        first.exit(0)
        yield sid, first


def test_goal_resume_restores_plan_mode_under_yolo_and_exits_safely(model):
    """/goal resume restores plan mode under --yolo (skipping only dontAsk) and exits to the approved mode without granting more."""
    # 1. --resume --yolo + /goal resume restores plan mode (Write refused), then ExitPlanMode without permissionMode returns to bypassPermissions.
    with _block_goal_in_plan_mode(model) as (sid, first):
        cfg = os.path.join(first.base, "config")
        with Session(model, args=STDIO + ["--resume", sid, "--cwd", first.cwd, "--yolo"], config=cfg) as s:
            model.scripts[s.key] = [
                tools(write(os.path.join(first.cwd, "blocked.txt"), "nope\n")),
                tools(("ExitPlanMode", {})),
                tools(write(os.path.join(first.cwd, "allowed.txt"), "ok\n")),
                tools(("UpdateGoal", {"status": "complete"})),
                text("done yolo"),
            ]
            s.init()
            s.user("/goal resume")
            r_write = s.tool_result()
            check(r_write.get("is_error") and "Plan mode is active" in r_write["content"], r_write["content"])
            check(not os.path.exists(os.path.join(first.cwd, "blocked.txt")), "Write created project file in restored plan mode")

            q_exit = s.incoming_request("can_use_tool")
            equal(q_exit["request"]["tool_name"], "ExitPlanMode")
            s.reply(q_exit, {"behavior": "allow", "updatedInput": {"approved": True}})
            r_exit = s.tool_result()
            check(not r_exit.get("is_error"), r_exit["content"])

            # Returned to pre-plan bypassPermissions: Write succeeds without prompting.
            r_write2 = s.tool_result()
            check(not r_write2.get("is_error"), r_write2["content"])
            r_done = s.tool_result()
            check(not r_done.get("is_error"), r_done["content"])
            equal(s.result()["result"], "done yolo")
            with open(os.path.join(first.cwd, "allowed.txt")) as f:
                equal(f.read(), "ok\n")
            s.end()
            s.exit(0)

    # 2. Leaving restored plan mode with explicit acceptEdits or unsupported auto never grants bypassPermissions.
    for requested_mode, next_tool, expect_prompt in (
        ("acceptEdits", bash("touch should_ask.txt"), True),
        ("auto", write("auto_fallback.txt", "ok\n"), True),
    ):
        with _block_goal_in_plan_mode(model) as (sid, first):
            cfg = os.path.join(first.base, "config")
            with Session(model, args=STDIO + ["--resume", sid, "--cwd", first.cwd, "--yolo"], config=cfg) as s:
                tool_call = next_tool if next_tool[0] != "Write" else write(os.path.join(first.cwd, next_tool[1]["file_path"]), next_tool[1]["content"])
                model.scripts[s.key] = [
                    tools(write(os.path.join(first.cwd, "blocked.txt"), "nope\n")),
                    tools(("ExitPlanMode", {})),
                    tools(tool_call),
                    tools(("UpdateGoal", {"status": "complete"})),
                    text("done " + requested_mode),
                ]
                s.init()
                s.user("/goal resume")
                r_write = s.tool_result()
                check(r_write.get("is_error") and "Plan mode is active" in r_write["content"], r_write["content"])

                q_exit = s.incoming_request("can_use_tool")
                equal(q_exit["request"]["tool_name"], "ExitPlanMode")
                s.reply(q_exit, {"behavior": "allow", "updatedInput": {"approved": True, "permissionMode": requested_mode}})
                r_exit = s.tool_result()
                check(not r_exit.get("is_error"), r_exit["content"])

                if expect_prompt:
                    q_next = s.incoming_request("can_use_tool")
                    equal(q_next["request"]["tool_name"], tool_call[0])
                    s.reply(q_next, {"behavior": "deny", "message": "not granted"})
                    r_next = s.tool_result()
                    check(r_next.get("is_error"), r_next["content"])
                r_done = s.tool_result()
                check(not r_done.get("is_error"), r_done["content"])
                equal(s.result()["result"], "done " + requested_mode)
                s.end()
                s.exit(0)

    # 3. --resume --permission-mode dontAsk skips restoring plan mode (matching QC isPlanStateBlockedByMode).
    with _block_goal_in_plan_mode(model) as (sid, first):
        cfg = os.path.join(first.base, "config")
        with Session(model, args=STDIO + ["--resume", sid, "--cwd", first.cwd, "--permission-mode", "dontAsk"], config=cfg) as s:
            model.scripts[s.key] = [
                tools(("ExitPlanMode", {})),
                tools(("UpdateGoal", {"status": "complete"})),
                text("done dontask"),
            ]
            s.init()
            s.user("/goal resume")
            r_exit = s.tool_result()
            check(r_exit.get("is_error") and "not in plan mode" in r_exit["content"].lower(), r_exit["content"])
            r_done = s.tool_result()
            check(not r_done.get("is_error"), r_done["content"])
            equal(s.result()["result"], "done dontask")
            s.end()
            s.exit(0)


def _extract_plan_path(text_content):
    marker = "**Plan file**: Write your plan to "
    idx = text_content.find(marker)
    check(idx >= 0, "missing plan file path in: " + text_content)
    rest = text_content[idx + len(marker):]
    return rest.splitlines()[0].strip()


def test_plan_mode_resume_keeps_second_draft_and_never_reuses_approved(model):
    """After approving plan A and writing draft B, resuming via set_permission_mode:plan or /goal resume keeps draft B; an approved-only plan A is never reused."""
    # 1. Approve plan A -> EnterPlanMode -> write draft B -> end -> --resume + set_permission_mode: plan keeps draft B.
    with Session(model, args=STDIO) as first:
        plan_a_box = []
        plan_b_box = []

        def script1(_body, n):
            if n == 1:
                return tools(("EnterPlanMode", {}))
            if n == 2:
                return tools(write(plan_a_box[0], "# Plan A\n"))
            if n == 3:
                return tools(("ExitPlanMode", {}))
            if n == 4:
                return tools(("EnterPlanMode", {}))
            if n == 5:
                return tools(write(plan_b_box[0], "# Draft B\n"))
            return text("draft b saved")

        model.scripts[first.key] = script1
        first.init()
        first.user("plan twice")
        q1 = first.incoming_request("can_use_tool")
        equal(q1["request"]["tool_name"], "EnterPlanMode")
        first.reply(q1, {"behavior": "allow"})
        r_enter_a = first.tool_result()
        plan_a = _extract_plan_path(r_enter_a["content"])
        plan_a_box.append(plan_a)

        r_wa = first.tool_result()
        check(not r_wa.get("is_error"), r_wa["content"])

        q_exit_a = first.incoming_request("can_use_tool")
        equal(q_exit_a["request"]["tool_name"], "ExitPlanMode")
        first.reply(q_exit_a, {"behavior": "allow", "updatedInput": {"approved": True}})
        r_exit_a = first.tool_result()
        check(not r_exit_a.get("is_error"), r_exit_a["content"])

        q2 = first.incoming_request("can_use_tool")
        equal(q2["request"]["tool_name"], "EnterPlanMode")
        first.reply(q2, {"behavior": "allow"})
        r_enter_b = first.tool_result()
        plan_b = _extract_plan_path(r_enter_b["content"])
        check(plan_b != plan_a, (plan_a, plan_b))
        plan_b_box.append(plan_b)

        r_wb = first.tool_result()
        check(not r_wb.get("is_error"), r_wb["content"])
        res1 = first.result()
        equal(res1["result"], "draft b saved")
        sid = res1["session_id"]
        first.end()
        first.exit(0)

        cfg = os.path.join(first.base, "config")
        with Session(model, args=STDIO + ["--resume", sid, "--cwd", first.cwd], config=cfg) as second:
            model.scripts[second.key] = [
                tools(("Edit", {"file_path": plan_b, "old_string": "# Draft B", "new_string": "# Draft B v2"})),
                text("kept draft b"),
            ]
            second.init()
            second.ok("set_permission_mode", mode="plan")
            second.user("continue draft")
            r_edit = second.tool_result()
            check(not r_edit.get("is_error"), r_edit["content"])
            equal(second.result()["result"], "kept draft b")
            req_text = json.dumps(second.requests()[0]["body"])
            check(plan_b in req_text, "resumed plan reminder did not keep draft B: " + req_text[-800:])
            with open(plan_b) as f:
                equal(f.read(), "# Draft B v2\n")
            second.end()
            second.exit(0)

    # 2. Same approve A -> draft B with a blocked goal -> --resume --yolo + /goal resume keeps draft B and stays read-only on project files.
    with Session(model, args=STDIO) as first:
        plan_a_box = []
        plan_b_box = []

        def script2(_body, n):
            if n == 1:
                return tools(("CreateGoal", {"objective": "Two plans", "max_turns": 4}))
            if n == 2:
                return tools(("EnterPlanMode", {}))
            if n == 3:
                return tools(write(plan_a_box[0], "# Plan A\n"))
            if n == 4:
                return tools(("ExitPlanMode", {}))
            if n == 5:
                return tools(("EnterPlanMode", {}))
            if n == 6:
                return tools(write(plan_b_box[0], "# Draft B\n"))
            if n == 7:
                return tools(("UpdateGoal", {"status": "blocked"}))
            return text("blocked on draft b")

        model.scripts[first.key] = script2
        first.init()
        first.user("start goal")
        check(not first.tool_result().get("is_error"), "CreateGoal failed")

        q1 = first.incoming_request("can_use_tool")
        first.reply(q1, {"behavior": "allow"})
        plan_a = _extract_plan_path(first.tool_result()["content"])
        plan_a_box.append(plan_a)
        check(not first.tool_result().get("is_error"), "Write A failed")

        q_exit = first.incoming_request("can_use_tool")
        first.reply(q_exit, {"behavior": "allow", "updatedInput": {"approved": True}})
        check(not first.tool_result().get("is_error"), "ExitPlanMode A failed")

        q2 = first.incoming_request("can_use_tool")
        first.reply(q2, {"behavior": "allow"})
        plan_b = _extract_plan_path(first.tool_result()["content"])
        check(plan_b != plan_a, (plan_a, plan_b))
        plan_b_box.append(plan_b)
        check(not first.tool_result().get("is_error"), "Write B failed")
        check(not first.tool_result().get("is_error"), "UpdateGoal blocked failed")
        res1 = first.result()
        sid = res1["session_id"]
        first.end()
        first.exit(0)

        cfg = os.path.join(first.base, "config")
        with Session(model, args=STDIO + ["--resume", sid, "--cwd", first.cwd, "--yolo"], config=cfg) as second:
            model.scripts[second.key] = [
                tools(write(os.path.join(first.cwd, "nope.txt"), "bad\n"), ("Edit", {"file_path": plan_b, "old_string": "# Draft B", "new_string": "# Draft B resumed"})),
                tools(("UpdateGoal", {"status": "complete"})),
                text("resumed draft b"),
            ]
            second.init()
            second.user("/goal resume")
            r_proj = second.tool_result()
            check(r_proj.get("is_error") and "Plan mode is active" in r_proj["content"], r_proj["content"])
            r_edit = second.tool_result()
            check(not r_edit.get("is_error"), r_edit["content"])
            check(not second.tool_result().get("is_error"), "UpdateGoal complete failed")
            equal(second.result()["result"], "resumed draft b")
            with open(plan_b) as f:
                equal(f.read(), "# Draft B resumed\n")
            check(not os.path.exists(os.path.join(first.cwd, "nope.txt")), "project file written")
            second.end()
            second.exit(0)

    # 3. Approved-only plan A must still NOT be reused after --resume + set_permission_mode: plan.
    with Session(model, args=STDIO) as first:
        plan_a_box = []

        def script3(_body, n):
            if n == 1:
                return tools(("EnterPlanMode", {}))
            if n == 2:
                return tools(write(plan_a_box[0], "# Approved A\n"))
            if n == 3:
                return tools(("ExitPlanMode", {}))
            return text("approved a")

        model.scripts[first.key] = script3
        first.init()
        first.user("plan once")
        q1 = first.incoming_request("can_use_tool")
        first.reply(q1, {"behavior": "allow"})
        plan_a = _extract_plan_path(first.tool_result()["content"])
        plan_a_box.append(plan_a)
        check(not first.tool_result().get("is_error"), "Write A failed")
        q_exit = first.incoming_request("can_use_tool")
        first.reply(q_exit, {"behavior": "allow", "updatedInput": {"approved": True}})
        check(not first.tool_result().get("is_error"), "ExitPlanMode A failed")
        res1 = first.result()
        sid = res1["session_id"]
        first.end()
        first.exit(0)

        cfg = os.path.join(first.base, "config")
        with Session(model, args=STDIO + ["--resume", sid, "--cwd", first.cwd], config=cfg) as second:
            model.scripts[second.key] = [
                tools(write(plan_a, "# Overwrite Approved A\n")),
                text("new plan only"),
            ]
            second.init()
            second.ok("set_permission_mode", mode="plan")
            second.user("new plan")
            r_over = second.tool_result()
            check(r_over.get("is_error") and "Plan mode is active" in r_over["content"], r_over["content"])
            equal(second.result()["result"], "new plan only")
            with open(plan_a) as f:
                equal(f.read(), "# Approved A\n")
            second.end()
            second.exit(0)
