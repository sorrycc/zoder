"""Tests against fake MCP and OAuth servers.

    python3 tests/protocol/run.py [--binary=PATH] [group or test name...]

Build the program first. Uses the harness of `tests/sdk`; nothing leaves this
machine.
"""

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE] + [os.path.join(HERE, "..", d) for d in ("sdk", "fixtures/mcp", "fixtures/oauth")]
import control_test  # noqa: E402

GROUPS = ("mcp_stdio", "mcp_http", "mcp_agent_private", "mcp_oauth_discovery", "mcp_oauth_refresh", "mcp_oauth_login")

if __name__ == "__main__":
    control_test.main(GROUPS, "")
