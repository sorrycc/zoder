"""Twenty agents that stream at the same time, while the host asks questions.
Run by `zig build stress-subagents`.

    python3 tests/sdk/stress_agents.py [--binary=PATH]
"""

import os
import sys
import time

for argument in sys.argv[1:]:
    if argument.startswith("--binary="):
        os.environ["ZIG_SDK_BIN"] = os.path.abspath(argument[9:])

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from cases_agents import agent  # noqa: E402
from cases_background import routes  # noqa: E402
from cases_permission import STDIO  # noqa: E402
from harness import FakeModel, Session, check, equal, text, tools  # noqa: E402

AGENTS = 20
PARTS = 150
LIMIT = 0.1


def main():
    model = FakeModel()
    names = ["agent %d" % i for i in range(AGENTS)]
    # Quotes, line breaks and other alphabets, in lines of different length.
    script = {n: [{"parts": ['%s:%d "é\\\n目" %s ' % (n, k, "x" * (k * 37 % 900)) for k in range(PARTS)], "pause": 0.02}] for n in names}
    main_script = [tools(*[agent(n) for n in names]), text("done")]
    with Session(model, routes(main_script, **script), args=STDIO + ["--include-partial-messages", "--forward-subagent-text"]) as s:
        s.init()
        s.user("go")
        s.asked(1 + AGENTS)
        took = []
        while not any(f["type"] == "result" for f in s.frames):
            started = time.monotonic()
            s.ok("mcp_status")
            took.append(time.monotonic() - started)
            time.sleep(0.05)
        frames = list(s.frames)
        s.end()
        s.exit(0)  # also checks that every line was JSON
    equal(next(f for f in frames if f["type"] == "result")["result"], "done")
    deltas = {}
    for f in frames:
        if f["type"] == "stream_event" and f["event"]["type"] == "content_block_delta":
            call = f["parent_tool_use_id"]
            deltas[call] = deltas.get(call, "") + f["event"]["delta"].get("text", "")
    whole = sorted(d for d in deltas.values() if d.startswith("agent"))
    equal(whole, sorted("".join(script[n][0]["parts"]) for n in names), "text of the agents")
    check(len(took) >= 20, "only %d questions while they ran" % len(took))
    check(max(took) < LIMIT, "an answer took %.0f ms" % (max(took) * 1000))
    print("%d frames of %d agents; %d questions, the slowest answer after %.0f ms" % (len(frames), AGENTS, len(took), max(took) * 1000))
    sys.stdout.flush()
    os._exit(0)


if __name__ == "__main__":
    main()
