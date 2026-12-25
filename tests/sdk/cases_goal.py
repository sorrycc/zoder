"""SDK goal control protocol: initialize.goalMaxTurns, set/get/resume/clear_goal, and goal events."""

from harness import Session, check, equal, text, tools


def goal_events(session):
    return [
        f for f in session.frames
        if f.get("type") == "system" and f.get("subtype") in ("goal_updated", "goal_cleared")
    ]


def test_initialize_goal_max_turns(model):
    with Session(model, [tools(("CreateGoal", {"objective": "Bounded"})), text("step 1"), text("step 2")]) as s:
        r = s.init(goalMaxTurns=2)
        check("goal_v1" in r["capabilities"] and "goal_resume_v1" in r["capabilities"], r["capabilities"])
        check(any(c["name"] == "goal" for c in r["commands"]), r["commands"])
        s.user("start")
        res = s.result()
        equal(res["subtype"], "success")
        got = s.ok("get_goal")["goal"]
        equal(got["objective"], "Bounded")
        equal(got["max_turns"], 2)
        equal(got["turns_used"], 2)
        equal(got["status"], "paused")
        s.end()
        s.exit(0)


def test_initialize_goal_max_turns_validation(model):
    for bad, expected in (
        ("2", "goalMaxTurns must be a number"),
        (None, "goalMaxTurns must be a number"),
        (True, "goalMaxTurns must be a number"),
        (0, "Goal maxTurns must be a positive safe integer or -1, received 0."),
        (-2, "Goal maxTurns must be a positive safe integer or -1, received -2."),
        (100000000000000000000, "Goal maxTurns must be a positive safe integer or -1, received 100000000000000000000."),
    ):
        with Session(model) as s:
            equal(s.error("initialize", goalMaxTurns=bad), expected)
            res = s.result()
            equal((res["subtype"], res["is_error"], res["errors"]), ("error_during_execution", True, [expected]))
            s.exit(1)


def test_goal_control_lifecycle_kickoff_and_events(model):
    script = [
        # Kickoff from set_goal -> hits 1-turn limit and auto-pauses
        text("kickoff turn 1"),
        # Kickoff from resume_goal -> completes goal
        tools(("UpdateGoal", {"status": "complete"})),
        text("finished after resume"),
    ]
    with Session(model, script) as s:
        s.init()
        equal(s.ok("get_goal"), {"goal": None})
        equal(s.ok("clear_goal"), {"cleared": False})

        # set_goal_max_turns updates default and resets to 100 on null.
        equal(s.ok("set_goal_max_turns", max_turns=1), {"goal_max_turns": 1})
        equal(s.ok("set_goal_max_turns", max_turns=None), {"goal_max_turns": 100})
        equal(s.ok("set_goal_max_turns", max_turns=1), {"goal_max_turns": 1})
        equal(s.error("set_goal_max_turns", max_turns="5"), "max_turns must be a number or null")
        equal(s.error("set_goal_max_turns", max_turns=0), "Goal maxTurns must be a positive safe integer or -1, received 0.")

        # set_goal while idle creates goal, emits goal_updated, and kicks off a turn.
        created = s.ok(
            "set_goal",
            objective="Ship SDK goals",
            credits_budget=12.5,
            custom_context={"tenant": "acme"},
        )["goal"]
        equal(created["objective"], "Ship SDK goals")
        equal(created["status"], "active")
        equal(created["max_turns"], 1)
        equal(created["credits_budget"], 12.5)
        res1 = s.result()
        equal(res1["subtype"], "success")
        equal(res1["result"], "kickoff turn 1")

        # After 1 turn, goal auto-paused with safety-limit event.
        paused = s.ok("get_goal")["goal"]
        equal(paused["status"], "paused")
        equal(paused["turns_used"], 1)
        equal(paused["max_turns"], 1)

        # Explicitly clearing credits_budget with null keeps the goal paused without kicking off.
        cleared_budget = s.ok("set_goal", credits_budget=None)["goal"]
        check("credits_budget" not in cleared_budget, cleared_budget)
        equal(cleared_budget["status"], "paused")

        # resume_goal reactivates, tops up max_turns (1 + 1 = 2), emits goal_updated, and kicks off.
        resumed = s.ok("resume_goal")["goal"]
        equal(resumed["status"], "active")
        equal(resumed["max_turns"], 2)
        res2 = s.result()
        equal(res2["subtype"], "success")
        equal(res2["result"], "finished after resume")
        equal(s.ok("get_goal"), {"goal": None})

        events = goal_events(s)
        subtypes = [(e["subtype"], e.get("reason"), e.get("goal", {}).get("status")) for e in events]
        check(("goal_updated", None, "active") in subtypes, subtypes)
        check(("goal_updated", "safety-limit", "paused") in subtypes, subtypes)
        check(("goal_cleared", "completed", None) in subtypes, subtypes)

        s.end()
        s.exit(0)


def test_goal_control_blocked_resume_and_clear(model):
    script = [
        tools(("CreateGoal", {"objective": "Need key", "max_turns": 4})),
        tools(("UpdateGoal", {"status": "blocked"})),
        text("waiting for user"),
        text("still working after resume"),
        tools(("UpdateGoal", {"status": "complete"})),
        text("all done"),
    ]
    with Session(model, script) as s:
        s.init()
        s.user("start")
        res1 = s.result()
        equal(res1["result"], "waiting for user")
        blocked = s.ok("get_goal")["goal"]
        equal(blocked["status"], "blocked")

        # Pause/clear validation and clear on a new goal.
        resumed = s.ok("resume_goal")["goal"]
        equal(resumed["status"], "active")
        res2 = s.result()
        equal(res2["result"], "all done")

        # Set a paused goal, then clear it with clear_goal -> emits goal_cleared(reason="user").
        s.ok("set_goal", objective="To clear", status="paused")
        equal(s.ok("clear_goal"), {"cleared": True})
        equal(s.ok("get_goal"), {"goal": None})

        events = goal_events(s)
        check(any(e["subtype"] == "goal_updated" and e.get("reason") == "blocked" for e in events), events)
        check(any(e["subtype"] == "goal_cleared" and e.get("reason") == "user" for e in events), events)
        s.end()
        s.exit(0)


def test_goal_control_validation_errors(model):
    with Session(model) as s:
        s.init()
        equal(s.error("set_goal", objective=42), "invalid objective")
        equal(s.error("set_goal", status="nope"), "invalid status")
        equal(s.error("set_goal", credits_budget="10"), "invalid credits_budget")
        equal(s.error("set_goal", status="paused"), "An objective is required when creating a new goal.")
        equal(s.error("set_goal", objective="x", credits_budget=0), "Goal creditsBudget must be a positive number, received 0.")
        s.end()
        s.exit(0)


def test_goal_slash_command_in_sdk(model):
    script = [
        text("turn 1"),
        text("turn 2"),
        tools(("UpdateGoal", {"status": "complete"})),
        text("resumed and done"),
    ]
    with Session(model, script) as s:
        s.init()
        s.user("/goal status")
        r0 = s.result()
        equal(r0["subtype"], "success")
        equal(r0["result"], "No active goal. Use /goal `<description>` to create one.")

        s.user("/goal Build feature --turns 2")
        r1 = s.result()
        equal(r1["subtype"], "success")
        equal(s.ok("get_goal")["goal"]["status"], "paused")

        s.user("/goal resume")
        r2 = s.result()
        equal(r2["subtype"], "success")
        equal(r2["result"], "resumed and done")
        equal(s.ok("get_goal"), {"goal": None})
        s.end()
        s.exit(0)
