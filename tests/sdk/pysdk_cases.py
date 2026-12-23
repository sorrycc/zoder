"""What the SDK must be able to do with this program. Run by run-pysdk.sh."""

import asyncio
import json
import os

import pytest
from qoder_agent_sdk import (
    AgentDefinition,
    HookMatcher,
    PermissionResultAllow,
    PermissionResultDeny,
    QoderAgentOptions,
    QoderSDKClient,
    ResultMessage,
    TaskNotificationMessage,
    TaskProgressMessage,
    TaskStartedMessage,
    ToolResultBlock,
    ToolUseBlock,
    create_sdk_mcp_server,
    qodercli_auth,
    query,
    tool,
)

pytestmark = [pytest.mark.asyncio, pytest.mark.timeout(60)]


def options(tmp_path, **more):
    return QoderAgentOptions(auth=qodercli_auth(), cwd=tmp_path, **more)


async def result_of(client):
    async for message in client.receive_response():
        if isinstance(message, ResultMessage):
            return message
    raise AssertionError("no result")


def probe(calls, wait=None):
    @tool("probe_value", "Probe a value.", {"value": str})
    async def probe_value(args):
        calls.append(args["value"])
        if wait:
            await wait.wait()
        return {"content": [{"type": "text", "text": "got " + args["value"]}]}

    return {"box": create_sdk_mcp_server(name="box", tools=[probe_value])}


async def test_one_turn(tmp_path):
    messages = [m async for m in query(prompt="Say ok.", options=options(tmp_path))]
    assert isinstance(messages[-1], ResultMessage)
    assert (messages[-1].is_error, messages[-1].result) == (False, "ok")


async def test_several_turns_and_interrupt(tmp_path):
    calls, never = [], asyncio.Event()
    opts = options(tmp_path, mcp_servers=probe(calls, never), permission_mode="bypassPermissions")
    async with QoderSDKClient(options=opts) as client:
        await client.query("Say ok.")
        assert (await result_of(client)).result == "ok"
        await client.query('Probe value "one".')
        while not calls:
            await asyncio.sleep(0.02)
        await client.interrupt()
        stopped = await result_of(client)
        assert stopped.is_error and stopped.terminal_reason == "aborted_tools"
        await client.query("Say ok.")
        assert (await result_of(client)).result == "ok"


async def test_permission_answers(tmp_path):
    calls, seen = [], []

    async def decide(name, value, context):
        seen.append((name, context.title, value["value"]))
        if value["value"] == "no":
            return PermissionResultDeny(message="refused by the test")
        return PermissionResultAllow(updated_input={"value": "changed"} if value["value"] == "change" else value)

    async with QoderSDKClient(options=options(tmp_path, mcp_servers=probe(calls), can_use_tool=decide)) as client:
        for word in ("yes", "no", "change"):
            await client.query('Probe value "%s".' % word)
            assert not (await result_of(client)).is_error
    assert calls == ["yes", "changed"]
    assert seen[0] == ("mcp__box__probe_value", "probe_value (box MCP Server)", "yes")


async def test_hook(tmp_path):
    calls = []

    async def stop(value, tool_use_id, context):
        assert value["hook_event_name"] == "PreToolUse" and tool_use_id
        return {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "not today"}}

    hooks = {"PreToolUse": [HookMatcher(matcher="probe", hooks=[stop])]}
    opts = options(tmp_path, mcp_servers=probe(calls), hooks=hooks, permission_mode="bypassPermissions")
    messages = [m async for m in query(prompt='Probe value "x".', options=opts)]
    assert calls == [] and "not today" in str(messages)


async def test_model_from_the_host(tmp_path):
    asked = []
    settings = json.load(open(os.environ["QZ_SETTINGS"]))
    url = settings["providers"]["p"]["baseUrl"].replace("/sdk/", "/custom/")

    async def choose(context):
        asked.append((context["purpose"], context["resolvedModel"]))
        return {"model": {"provider": "other", "model": "x1", "api_key": "secret-key", "url": url, "style": "openai"}}

    messages = [m async for m in query(prompt="Say ok.", options=options(tmp_path, resolve_model=choose))]
    assert (messages[-1].is_error, messages[-1].result) == (False, "custom x1 Bearer secret-key")
    assert asked == [("main", "p/m1")]


async def test_model_choice_that_fails(tmp_path):
    def choose(context):
        raise RuntimeError("no budget")

    async with QoderSDKClient(options=options(tmp_path, resolve_model=choose)) as client:
        await client.query("Say ok.")
        failed = await result_of(client)
        assert failed.is_error and "no budget" in str(failed.errors)


async def test_controls(tmp_path):
    async with QoderSDKClient(options=options(tmp_path)) as client:
        await client.set_permission_mode("acceptEdits")
        await client.set_model("p/m1")
        assert await client.get_mcp_status() == {"mcpServers": []}
        with pytest.raises(Exception, match="Unknown model: nope"):
            await client.set_model("nope")
        with pytest.raises(Exception, match='Unsupported control request type: "get_context_usage"'):
            await client.get_context_usage()


# ---- agents ------------------------------------------------------------------
# What `tests/agents` of the SDK wants to know, without an account; see
# `not_run` in expected.json for each of the originals.


def steps(*list_):
    return "STEPS " + json.dumps(list_)


def delegate(kind, *does, **more):
    return ["Agent", {"description": "Ask " + kind, "subagent_type": kind, "prompt": steps(*does), "run_in_background": False, **more}]


class Run:
    """What a host saw of one query."""

    def __init__(self, messages):
        self.result = next(m for m in messages if isinstance(m, ResultMessage))
        self.started = [m for m in messages if isinstance(m, TaskStartedMessage)]
        self.progress = [m for m in messages if isinstance(m, TaskProgressMessage)]
        self.ended = {m.task_id: m.status for m in messages if isinstance(m, TaskNotificationMessage)}
        blocks = [b for m in messages if isinstance(getattr(m, "content", None), list) for b in m.content]
        self.calls = [b for b in blocks if isinstance(b, ToolUseBlock)]
        own = {b.id for b in self.calls if b.name == "Agent"}
        results = [b for b in blocks if isinstance(b, ToolResultBlock)]
        self.answers = [str(b.content) for b in results if b.tool_use_id in own]
        self.inner = [str(b.content) for b in results if b.tool_use_id not in own]


async def run_agents(tmp_path, agents, *does, **more):
    opts = options(tmp_path, agents=agents, allowed_tools=["Agent"], **{"permission_mode": "bypassPermissions", **more})
    async with QoderSDKClient(options=opts) as client:
        await client.query(steps(*does))
        messages = [m async for m in client.receive_response()]
        listed = {a["name"]: a for a in client.supported_agents()} if hasattr(client, "supported_agents") else None
        if listed is not None:
            assert set(agents) <= set(listed)
            for name, d in agents.items():
                assert listed[name]["description"] == d.description
    run = Run(messages)
    assert not run.result.is_error
    return run


async def test_agent_without_tools_gets_those_of_its_parent(tmp_path):
    (tmp_path / "data").write_text("MARKER\n")
    agents = {"reader": AgentDefinition("Reads.", "You read.", maxTurns=3)}
    run = await run_agents(tmp_path, agents, [delegate("reader", [["Read", {"file_path": str(tmp_path / "data")}]], "seen")], "done")
    assert "MARKER" in run.inner[0] and run.answers == ["seen"]
    assert list(run.ended.values()) == ["completed"]


async def test_agent_with_a_list_of_tools(tmp_path):
    (tmp_path / "data").write_text("MARKER\n")
    agents = {"reader": AgentDefinition("Reads.", "You read.", tools=["Read"], maxTurns=4)}
    does = [["Read", {"file_path": str(tmp_path / "data")}]], [["Bash", {"command": "touch " + str(tmp_path / "made")}]], "MARKER"
    run = await run_agents(tmp_path, agents, [delegate("reader", *does)], "done")
    assert "MARKER" in run.inner[0] and 'Tool "Bash" not found' in run.inner[1]
    assert run.answers == ["MARKER"] and not (tmp_path / "made").exists()
    assert [p.last_tool_name for p in run.progress][0] == "Read"
    assert {p.task_id for p in run.progress} == {run.started[0].task_id}


async def test_agent_without_a_disallowed_tool(tmp_path):
    (tmp_path / "data").write_text("MARKER\n")
    read = [["Read", {"file_path": str(tmp_path / "data")}]]
    agents = {"sealed": AgentDefinition("Sealed.", "You try.", disallowedTools=["Read"]), "open": AgentDefinition("Open.", "You read.")}
    run = await run_agents(tmp_path, agents, [delegate("sealed", read, "no")], [delegate("open", read, "yes")], "done")
    assert 'Tool "Read" not found' in run.inner[0] and "MARKER" in run.inner[1]
    assert run.answers == ["no", "yes"]


async def test_agent_with_a_limit_of_turns(tmp_path):
    for name in "abc":
        (tmp_path / name).write_text(name * 3 + "\n")
    does = [[["Read", {"file_path": str(tmp_path / name)}]] for name in "abc"] + ["all of them"]
    for limit in (1, 8):
        agents = {"limited": AgentDefinition("Reads files.", "You read.", tools=["Read"], maxTurns=limit)}
        run = await run_agents(tmp_path, agents, [delegate("limited", *does)], "done")
        # The original wants "failed" for the first; both programs say this.
        assert list(run.ended.values()) == ["completed"]
        assert len(run.inner) == min(limit, 3)
        assert ("Reached the maximum turn limit (1)" in run.answers[0]) == (limit == 1)
        assert ("all of them" in run.answers[0]) == (limit == 8)


@pytest.mark.parametrize("mode", ["default", "acceptEdits", "bypassPermissions", "yolo", "dontAsk", "auto", "plan"])
async def test_agent_with_a_permission_mode(tmp_path, mode):
    target = tmp_path / "made"
    agents = {"writer": AgentDefinition("Writes.", "You write.", permissionMode=mode, tools=["Write"])}
    does = [["Write", {"file_path": str(target), "content": "MARKER"}]], "over"
    run = await run_agents(tmp_path, agents, [delegate("writer", *does)], "done", permission_mode="default")
    # Nobody answers questions here.
    assert target.exists() == (mode in ("acceptEdits", "bypassPermissions", "yolo"))
    if mode == "plan":  # there is none; the original expects one
        assert "requires plan mode, which is not supported" in run.answers[0]
    else:
        assert run.answers == ["over"]


async def test_main_conversation_as_an_agent_of_the_host(tmp_path):
    agents = {"greeter": AgentDefinition("Greets.", "You are the greeter.", tools=["Read"], maxTurns=2)}
    async with QoderSDKClient(options=options(tmp_path, agent="greeter", agents=agents)) as client:
        await client.query("SYSTEM")
        assert "You are the greeter." in (await result_of(client)).result
        await client.query(steps([["Bash", {"command": "true"}]], "tried"))
        run = Run([m async for m in client.receive_response()])
        assert run.result.result == "tried" and 'Tool "Bash" not found' in run.inner[0]


async def test_agent_keeps_what_it_saw_to_itself(tmp_path):
    (tmp_path / "secret").write_text("FILE_SECRET\n")
    agents = {"worker": AgentDefinition("Works.", "You work.", tools=["Bash", "Read"], permissionMode="bypassPermissions", maxTurns=4)}
    does = [["Read", {"file_path": str(tmp_path / "secret")}]], [["Bash", {"command": "echo ECHO_$((40+2))"}]], "WORKER_DONE"
    run = await run_agents(tmp_path, agents, [delegate("worker", *does)], "done")
    assert {c.name for c in run.calls} == {"Agent", "Read", "Bash"}
    assert "FILE_SECRET" in run.inner[0] and "ECHO_42" in run.inner[1]
    assert run.answers == ["WORKER_DONE"]
    assert run.started[0].tool_use_id in {c.id for c in run.calls if c.name == "Agent"}


async def test_tasks_of_several_agents(tmp_path):
    agents = {name: AgentDefinition("Says " + name, "You say it.", maxTurns=2) for name in ("alpha", "beta")}
    run = await run_agents(tmp_path, agents, [delegate("alpha", "ALPHA_OK"), delegate("beta", "BETA_OK")], "done")
    tasks = [t.task_id for t in run.started]
    assert len(tasks) == 2 and len(set(tasks)) == 2 and set(run.ended) == set(tasks)
    assert {t.tool_use_id for t in run.started} == {c.id for c in run.calls}
    assert run.answers == ["ALPHA_OK", "BETA_OK"]
