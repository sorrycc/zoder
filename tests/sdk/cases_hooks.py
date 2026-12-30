"""Hooks that call back into the host."""

import json
import os

from harness import Session, check, equal, text, tools


def bash(command):
    return tools(("Bash", {"command": command}))


def begin(model, hooks, *script, args=("--yolo",)):
    s = Session(model, list(script), args=args)
    s.init(hooks=hooks)
    s.user("go")
    return s


def on(event, *ids, **more):
    return {event: [{"matcher": None, "hookCallbackIds": list(ids), **more}]}


def specific(event, **fields):
    return {"hookSpecificOutput": {"hookEventName": event, **fields}}


def test_input(model):
    with begin(model, on("PreToolUse", "hook_0"), bash("touch a"), text("done")) as s:
        q = s.incoming_request("hook_callback")["request"]
        equal((q["callback_id"], q["tool_use_id"]), ("hook_0", "call_1_0"))
        v = q["input"]
        equal((v["hook_event_name"], v["tool_name"], v["tool_input"], v["tool_use_id"]), ("PreToolUse", "Bash", {"command": "touch a"}, "call_1_0"))
        equal((v["cwd"], v["permission_mode"], v["model"]), (s.cwd, "yolo", "m1"))
        equal(v["session_id"], s.frames[0]["session_id"])
        check(v["transcript_path"].endswith(v["session_id"] + ".jsonl"), v["transcript_path"])
        check(not os.path.exists(s.path("a")), "ran before the hook")
        s.reply(s.frames[-1])
        s.result()
        check(os.path.exists(s.path("a")), "did not run")


def test_deny(model):
    with begin(model, on("PreToolUse", "h"), bash("touch a"), text("done")) as s:
        s.reply(s.incoming_request("hook_callback"), specific("PreToolUse", permissionDecision="deny", permissionDecisionReason="no way"))
        equal(s.tool_result()["content"], "Error: no way")
        s.result()
        check(not os.path.exists(s.path("a")), "ran")


def test_several_hooks(model):
    """All run at once; one refusal is enough."""
    hooks = {"PreToolUse": [{"matcher": "Bash", "hookCallbackIds": ["a", "b"]}, {"matcher": "Read", "hookCallbackIds": ["c"]}]}
    with begin(model, hooks, bash("touch a"), text("done")) as s:
        first = s.incoming_request("hook_callback")
        second = s.incoming_request("hook_callback")
        equal([first["request"]["callback_id"], second["request"]["callback_id"]], ["a", "b"])
        s.reply(second, {"decision": "approve"})
        s.reply(first, {"decision": "block", "reason": "stop"})
        equal(s.tool_result()["content"], "Error: stop")
        s.result()


def test_last_changed_input_wins(model):
    with begin(model, on("PreToolUse", "a", "b"), bash("touch one"), text("done")) as s:
        first = s.incoming_request("hook_callback")
        second = s.incoming_request("hook_callback")
        s.reply(second, specific("PreToolUse", updatedInput={"command": "touch three"}))
        s.reply(first, specific("PreToolUse", updatedInput={"command": "touch two"}))
        s.result()
        equal(os.listdir(s.cwd), ["three"])


def test_failures_do_not_block_or_allow(model):
    """The permission rules still decide, here without anybody to ask."""
    for answer in ("error", "invalid"):
        with begin(model, on("PreToolUse", "h"), bash("touch a"), text("done"), args=()) as s:
            q = s.incoming_request("hook_callback")
            if answer == "error":
                s.refuse(q, "callback crashed")
            else:
                s.reply(q, {"decision": "approve", "continue": "yes"})
            check("no approval surface" in s.tool_result()["content"], "refusal")
            s.result()
            check(not os.path.exists(s.path("a")), "ran")
            equal("is not valid" in s.stderr(), answer == "invalid", "warning")


def test_timeout(model):
    with begin(model, on("PreToolUse", "h", timeout=0.3), bash("touch a"), text("done")) as s:
        q = s.incoming_request("hook_callback")
        s.cancel_of(q, 2)
        s.result()
        check(os.path.exists(s.path("a")), "a timeout blocked the tool")
        s.reply(q, {"decision": "block"})  # too late


def test_end_of_a_closed_session(model):
    """Closing the session cancels everything else, but not the hooks that wait for it."""
    command = {"type": "command", "command": "sleep 0.3; touch $QODER_PROJECT_DIR/ended"}
    with Session(model, [text("done")], args=["--include-hook-events"], settings={"hooks": {"SessionEnd": [{"hooks": [command]}]}}) as s:
        s.init()
        s.user("go")
        s.result()
        s.ask("end_session")
        s.process.wait(10)
        s.reader.join(5)
        equal([f["outcome"] for f in s.frames if f.get("subtype") == "hook_response"], ["success"])
        check(os.path.exists(s.path("ended")), "the hook did not finish")


def test_permission_request(model):
    with begin(model, on("PermissionRequest", "h"), bash("touch a"), text("done"), args=()) as s:
        q = s.incoming_request("hook_callback")
        equal(q["request"]["input"]["hook_event_name"], "PermissionRequest")
        s.reply(q, specific("PermissionRequest", decision={"behavior": "allow", "updatedInput": {"command": "touch b"}}))
        s.result()
        equal(os.listdir(s.cwd), ["b"])


def test_permission_request_deny(model):
    with begin(model, on("PermissionRequest", "h"), bash("touch a"), text("done"), args=()) as s:
        s.reply(s.incoming_request("hook_callback"), specific("PermissionRequest", decision={"behavior": "deny", "message": "never"}))
        equal(s.tool_result()["content"], "Error: never")


def test_after_the_tool(model):
    hooks = {**on("PostToolUse", "ok"), **on("PostToolUseFailure", "bad")}
    with begin(model, hooks, bash("echo out"), bash("exit 3"), text("done")) as s:
        q = s.incoming_request("hook_callback")
        equal(q["request"]["callback_id"], "ok")
        check("out" in str(q["request"]["input"]["tool_response"]), "no response")
        s.reply(q)
        q = s.incoming_request("hook_callback")
        equal(q["request"]["callback_id"], "bad")
        check("3" in q["request"]["input"]["error"], q["request"]["input"]["error"])
        s.reply(q)
        s.result()


def said(s, number):
    """Everything the model saw with one request."""
    return str(s.requests()[number]["body"]["messages"])


def test_context_for_the_model(model):
    hooks = {**on("SessionStart", "start"), **on("PreToolUse", "pre"), **on("PostToolUse", "post")}
    with Session(model, [bash("echo out"), text("done")], args=["--yolo"]) as s:
        s.init(hooks=hooks)
        s.user("go")
        s.reply(s.incoming_request("hook_callback"), specific("SessionStart", additionalContext="note one"))
        s.reply(s.incoming_request("hook_callback"), specific("PreToolUse", additionalContext="note two"))
        s.reply(s.incoming_request("hook_callback"), {"decision": "block", "reason": "note four", **specific("PostToolUse", additionalContext="note three")})
        equal(s.result()["result"], "done")
        check("note one" in said(s, 0), "no context from SessionStart")
        for note in ("note two", "note three", "note four"):
            check(note in said(s, 1), "%s is missing: %s" % (note, said(s, 1)))


def test_events_that_never_happen(model):
    with Session(model, [text("done")]) as s:
        s.init(hooks={**on("ConfigChange", "h"), **on("PreToolUse", "p")})
        s.user("go")
        s.result()
        check("ConfigChange hooks are not supported yet by zoder" in s.stderr(), "no warning")
        check("PreToolUse" not in s.stderr(), "a warning too many")


def test_file_changed_after_write(model):
    with Session(model, args=["--yolo"]) as s:
        other = s.path("other.txt")
        note = s.path("note.txt")
        model.scripts[s.key] = [
            tools(("Write", {"file_path": other, "content": "skip\n"})),
            tools(("Write", {"file_path": note, "content": "v1\n"})),
            tools(("Write", {"file_path": note, "content": "v2\n"})),
            text("done"),
        ]
        s.init(hooks={"FileChanged": [{"matcher": r"note\.txt", "hookCallbackIds": ["fc"]}]})
        s.user("go")
        q1 = s.incoming_request("hook_callback")
        v1 = q1["request"]["input"]
        equal((q1["request"]["callback_id"], v1["hook_event_name"], v1["file_path"], v1["event"]), ("fc", "FileChanged", note, "add"))
        s.reply(q1)
        q2 = s.incoming_request("hook_callback")
        v2 = q2["request"]["input"]
        equal((q2["request"]["callback_id"], v2["hook_event_name"], v2["file_path"], v2["event"]), ("fc", "FileChanged", note, "change"))
        s.reply(q2)
        equal(s.result()["result"], "done")
        callbacks = [f for f in s.frames if f.get("type") == "control_request" and f["request"].get("subtype") == "hook_callback"]
        equal(len(callbacks), 2)
        check("FileChanged" not in s.stderr(), s.stderr())


def test_prompt_and_stop(model):
    with Session(model, [text("one"), text("two")]) as s:
        s.init(hooks={**on("UserPromptSubmit", "p"), **on("Stop", "s")})
        s.user("go")
        q = s.incoming_request("hook_callback")
        equal(q["request"]["input"]["prompt"], "go")
        s.reply(q, specific("UserPromptSubmit", additionalContext="note one"))
        q = s.incoming_request("hook_callback")
        equal((q["request"]["input"]["stop_hook_active"], q["request"]["input"]["last_assistant_message"]), (False, "one"))
        s.reply(q, {"decision": "block", "reason": "go on"})
        q = s.incoming_request("hook_callback")
        equal(q["request"]["input"]["stop_hook_active"], True)
        s.reply(q)
        equal(s.result()["num_turns"], 2)
        check("note one" in said(s, 0) and "go on" in said(s, 1), said(s, 1))


def test_refused_prompt(model):
    """The session goes on with the next message."""
    with Session(model, [text("one")]) as s:
        s.init(hooks=on("UserPromptSubmit", "p"))
        s.user("bad")
        s.reply(s.incoming_request("hook_callback"), {"decision": "block", "reason": "no"})
        r = s.result()
        equal((r["is_error"], r["errors"]), (True, ["Agent execution blocked by hook"]))
        s.user("good")
        s.reply(s.incoming_request("hook_callback"))
        equal(s.result()["result"], "one")
        check("bad" not in said(s, 0), "the model saw it")


def test_permission_request_interrupts(model):
    with begin(model, on("PermissionRequest", "h"), bash("touch a"), text("never"), args=()) as s:
        s.reply(s.incoming_request("hook_callback"), specific("PermissionRequest", decision={"behavior": "deny", "message": "never", "interrupt": True}))
        s.result()
        equal(len(s.requests()), 1)


def test_permission_request_changes_rules(model):
    update = {"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "touch:*"}], "behavior": "allow", "destination": "session"}
    with begin(model, on("PermissionRequest", "h"), bash("touch a"), bash("touch b"), text("done"), args=()) as s:
        s.reply(s.incoming_request("hook_callback"), specific("PermissionRequest", decision={"behavior": "allow", "updatedPermissions": [update]}))
        s.result()
        equal(sorted(os.listdir(s.cwd)), ["a", "b"])


def test_large_result(model):
    with begin(model, on("PostToolUse", "h"), tools(("StubEcho", {"text": "é" * 700_000})), text("done")) as s:
        # Both the input and the response are that large, so nothing helps.
        s.result()
        check("too large" in s.stderr(), "no warning")
    with Session(model, args=["--yolo"]) as s:
        with open(s.path("big"), "w") as f:
            f.write(("a" + "x" * 100 + "\n") * 8000)
        edit = ("Edit", {"file_path": s.path("big"), "old_string": "a", "new_string": "b", "replace_all": True})
        model.scripts[s.key] = [tools(("Read", {"file_path": s.path("big"), "limit": 5})), tools(edit), text("done")]
        s.init(hooks={"PostToolUse": [{"matcher": "Edit", "hookCallbackIds": ["h"]}]})
        s.user("go")
        q = s.incoming_request("hook_callback")
        response = q["request"]["input"]["tool_response"]
        check(response["truncated"] and response["original_bytes"] > 1_000_000, str(response)[:200])
        check(0 < len(response["preview"].encode()) <= 32768, "preview")
        s.reply(q)
        s.result()


def test_session_start(model):
    with Session(model, [text("done")]) as s:
        s.init(hooks={**on("SessionStart", "h"), "Nonsense": [{"hookCallbackIds": ["x"]}], "Stop": [{}]})
        s.user("go")
        q = s.incoming_request("hook_callback")
        equal(q["request"]["input"]["source"], "startup")
        check("tool_use_id" not in q["request"], "a tool id")
        equal(len(s.requests()), 0)
        s.reply(q)
        s.result()


def test_interrupt_during_a_hook(model):
    with begin(model, on("PreToolUse", "h"), bash("touch a"), text("two")) as s:
        q = s.incoming_request("hook_callback")
        s.ask("interrupt")
        s.cancel_of(q)
        s.result()
        check(not os.path.exists(s.path("a")), "ran")
        s.user("again")
        equal(s.result()["result"], "two")


def test_input_ends_during_a_hook(model):
    with begin(model, on("PreToolUse", "h"), bash("touch a"), text("done"), args=()) as s:
        s.incoming_request("hook_callback")
        s.end()
        s.exit(0)
        check(not os.path.exists(s.path("a")), "ran")


def stopped_by(model, event):
    """`continue: false` lets the batch finish, then nobody asks the model."""
    script = [tools(("Bash", {"command": "touch a"}), ("StubEcho", {"text": "x"})), text("next turn")]
    with Session(model, script, args=["--yolo"]) as s:
        s.init(hooks={event: [{"matcher": "Bash", "hookCallbackIds": ["h"]}]})
        s.user("go")
        s.reply(s.incoming_request("hook_callback"), {"continue": False, "stopReason": "budget used"})
        first, second = s.tool_result(), s.tool_result()
        r = s.result()
        equal((r["subtype"], r["is_error"], r["terminal_reason"], r["num_turns"]), ("success", False, "hook_stopped", 1))
        equal(len(s.requests()), 1)
        equal(second["content"], "x")
        s.user("go on")
        equal(s.result()["result"], "next turn")
        check("budget used" in json.dumps(s.requests()[1]["body"]["messages"]), "the model does not learn why")
        s.end()
        s.exit(0)
        return first, os.path.exists(s.path("a")) if os.path.isdir(s.cwd) else None


def test_stop_after_a_tool(model):
    first, ran = stopped_by(model, "PostToolUse")
    check(not first.get("is_error") and ran, "the result of the tool is lost")


def test_stop_before_a_tool(model):
    first, ran = stopped_by(model, "PreToolUse")
    equal((first["content"], ran), ("Error: Agent execution stopped by hook: budget used", False))


def test_stop_after_a_failed_tool(model):
    with begin(model, on("PostToolUseFailure", "h"), bash("exit 3"), text("never")) as s:
        s.reply(s.incoming_request("hook_callback"), {"continue": False})
        equal(s.result()["terminal_reason"], "hook_stopped")
        equal(len(s.requests()), 1)


def test_model_switch_hooks(model):
    """PreModelSwitch can veto (deny or ask in SDK); PostModelSwitch injects context into the next turn."""
    hooks = {
        "PreModelSwitch": [{"matcher": "m2", "hookCallbackIds": ["pre"]}],
        "PostModelSwitch": [{"matcher": "m2", "hookCallbackIds": ["post"]}],
    }
    with Session(model, [text("after switch")]) as s:
        s.init(hooks=hooks)
        # 1. Explicit deny blocks set_model and leaves model unchanged.
        rid1 = s.ask("set_model", model="p/m2")
        q1 = s.incoming_request("hook_callback")
        v1 = q1["request"]["input"]
        equal((q1["request"]["callback_id"], v1["hook_event_name"], v1["from_model"], v1["to_model"]),
              ("pre", "PreModelSwitch", "m1", "m2"))
        check("permission_mode" not in v1 and "workspace_dirs" not in v1, str(v1))
        s.reply(q1, {"hookSpecificOutput": {"hookEventName": "PreModelSwitch", "permissionDecision": "deny", "permissionDecisionReason": "locked"}})
        resp1 = s.response(rid1)
        equal((resp1["subtype"], resp1["error"], resp1.get("code")), ("error", "locked", "MODEL_SWITCH_BLOCKED_BY_HOOK"))
        equal([m["isDefault"] for m in s.ok("get_models")["models"]], [True, False])

        # 2. `ask` also blocks SDK set_model (no interactive confirmation prompt).
        rid2 = s.ask("set_model", model="p/m2")
        q2 = s.incoming_request("hook_callback")
        s.reply(q2, {"hookSpecificOutput": {"hookEventName": "PreModelSwitch", "permissionDecision": "ask", "permissionDecisionReason": "confirm?"}})
        resp2 = s.response(rid2)
        equal((resp2["subtype"], resp2["error"], resp2.get("code")), ("error", "confirm?", "MODEL_SWITCH_BLOCKED_BY_HOOK"))
        equal([m["isDefault"] for m in s.ok("get_models")["models"]], [True, False])

        # 2b. A concurrent same-model set_model supersedes an in-flight PreModelSwitch.
        rid2b = s.ask("set_model", model="p/m2")
        q2b = s.incoming_request("hook_callback")
        s.ok("set_model", model="p/m1")
        s.reply(q2b, {"decision": "allow"})
        resp2b = s.response(rid2b)
        equal(resp2b["subtype"], "error")
        check("cancelled" in resp2b["error"], str(resp2b))
        equal([m["isDefault"] for m in s.ok("get_models")["models"]], [True, False])

        # 3. Allow switches model, fires PostModelSwitch, and injects additionalContext on the next turn.
        rid3 = s.ask("set_model", model="p/m2")
        q3 = s.incoming_request("hook_callback")
        equal(q3["request"]["callback_id"], "pre")
        s.reply(q3, {"decision": "allow"})
        q4 = s.incoming_request("hook_callback")
        v4 = q4["request"]["input"]
        equal((q4["request"]["callback_id"], v4["hook_event_name"], v4["from_model"], v4["to_model"]),
              ("post", "PostModelSwitch", "m1", "m2"))
        s.reply(q4, {"hookSpecificOutput": {"hookEventName": "PostModelSwitch", "additionalContext": "switched to m2"}})
        equal(s.response(rid3)["subtype"], "success")
        equal([m["isDefault"] for m in s.ok("get_models")["models"]], [False, True])

        s.user("hello")
        equal(s.result()["result"], "after switch")
        check("PostModelSwitch hook additional context: switched to m2" in said(s, 0), said(s, 0))
        check("PreModelSwitch" not in s.stderr() and "PostModelSwitch" not in s.stderr(), s.stderr())


def test_cwd_changed_and_query_end(model):
    """Bash cd fires CwdChanged; top-level turn completion fires QueryEnd with reason and model."""
    hooks = {
        "CwdChanged": [{"hookCallbackIds": ["cwd"]}],
        "QueryEnd": [{"matcher": "end_turn", "hookCallbackIds": ["qe"]}],
    }
    with Session(model, args=["--yolo"]) as s:
        os.makedirs(s.path("sub"), exist_ok=True)
        model.scripts[s.key] = [bash("cd sub"), text("done")]
        s.init(hooks=hooks)
        s.user("go")
        q_cwd = s.incoming_request("hook_callback")
        v_cwd = q_cwd["request"]["input"]
        equal((q_cwd["request"]["callback_id"], v_cwd["hook_event_name"]), ("cwd", "CwdChanged"))
        equal((os.path.realpath(v_cwd["old_cwd"]), os.path.realpath(v_cwd["new_cwd"]), os.path.realpath(v_cwd["cwd"])),
              (os.path.realpath(s.cwd), os.path.realpath(s.path("sub")), os.path.realpath(s.path("sub"))))
        s.reply(q_cwd)

        q_qe = s.incoming_request("hook_callback")
        v_qe = q_qe["request"]["input"]
        equal((q_qe["request"]["callback_id"], v_qe["hook_event_name"], v_qe["reason"], v_qe["model"]),
              ("qe", "QueryEnd", "end_turn", "p/m1"))
        check(bool(v_qe.get("request_set_id")), str(v_qe))
        s.reply(q_qe)
        equal(s.result()["result"], "done")
        check("CwdChanged" not in s.stderr() and "QueryEnd" not in s.stderr(), s.stderr())


def test_instructions_loaded_hook(model):
    """Startup AGENTS.md, @import, and JIT conditional rules fire InstructionsLoaded."""
    hooks = {"InstructionsLoaded": [{"hookCallbackIds": ["il"]}]}
    with Session(model, args=["--yolo"]) as s:
        os.makedirs(s.path(".qoder/rules"), exist_ok=True)
        os.makedirs(s.path("sub"), exist_ok=True)
        with open(s.path("AGENTS.md"), "w") as f:
            f.write("ROOT_DOC\n@./extra.md\n")
        with open(s.path("extra.md"), "w") as f:
            f.write("EXTRA_DOC\n")
        with open(s.path(".qoder/rules/py.md"), "w") as f:
            f.write('---\npaths: ["sub/*.py"]\n---\nPY_RULE\n')
        with open(s.path("sub/app.py"), "w") as f:
            f.write("x = 1\n")
        model.scripts[s.key] = [tools(("Read", {"file_path": s.path("sub/app.py")})), text("done")]
        s.init(hooks=hooks)
        s.user("go")
        seen = []
        while len(seen) < 3:
            q = s.incoming_request("hook_callback")
            seen.append(q["request"]["input"])
            s.reply(q)
        equal(s.result()["result"], "done")
        by_base = {os.path.basename(v["file_path"]): v for v in seen}
        equal(by_base["AGENTS.md"]["load_reason"], "session_start")
        equal(by_base["AGENTS.md"]["memory_type"], "Project")
        equal(by_base["extra.md"]["load_reason"], "include")
        check(by_base["extra.md"]["parent_file_path"].endswith("AGENTS.md"), str(by_base["extra.md"]))
        equal(by_base["py.md"]["load_reason"], "path_glob_match")
        equal(by_base["py.md"]["globs"], ["sub/*.py"])
        check(by_base["py.md"]["trigger_file_path"].endswith("sub/app.py"), str(by_base["py.md"]))
        check("InstructionsLoaded" not in s.stderr(), s.stderr())
