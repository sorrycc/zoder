"""What the SDK must be able to do with this program. Run by run-pysdk.sh."""

import asyncio
import json
import os

import pytest
from qoder_agent_sdk import (
    HookMatcher,
    PermissionResultAllow,
    PermissionResultDeny,
    QoderAgentOptions,
    QoderSDKClient,
    ResultMessage,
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
