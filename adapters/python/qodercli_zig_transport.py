"""Runs qodercli-zig from the Qoder Agent SDK for Python, v1.0.18 and later.

These versions send every session to a shared daemon, which qodercli-zig does
not have. A custom transport keeps the older way, one process per session:

    from qodercli_zig_transport import ZigCLITransport

    options = QoderAgentOptions(cli_path="/path/to/qodercli-zig", auth=qodercli_auth())
    async with QoderSDKClient(options=options, transport=ZigCLITransport(prompt="", options=options)) as client:
        ...

`query(..., transport=...)` works the same. Every session needs a transport of
its own. Up to v1.0.17 none of this is needed: `cli_path` is enough.

The base class is internal to the SDK and can change with any release; tested
with v1.0.20.
"""

from qoder_agent_sdk._internal.transport.subprocess_cli import SubprocessCLITransport


class ZigCLITransport(SubprocessCLITransport):
    """The SDK sends exactly `SubprocessCLITransport` to the daemon, but not a subclass."""
