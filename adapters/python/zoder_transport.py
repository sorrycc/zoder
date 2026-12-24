"""Runs zoder from the Qoder Agent SDK for Python, v1.0.18 and later.

These versions send every session to a shared daemon, which zoder does not
have. A custom transport keeps the older way, one process per session:

    from zoder_transport import ZoderCLITransport

    options = QoderAgentOptions(cli_path="/path/to/zoder", auth=qodercli_auth())
    async with QoderSDKClient(options=options, transport=ZoderCLITransport(prompt="", options=options)) as client:
        ...

`query(..., transport=...)` works the same. Every session needs a transport of
its own. Up to v1.0.17 none of this is needed: `cli_path` is enough.

The base class is internal to the SDK and can change with any release; tested
with v1.0.20.
"""

from qoder_agent_sdk._internal.transport.subprocess_cli import SubprocessCLITransport


class ZoderCLITransport(SubprocessCLITransport):
    """The SDK sends exactly `SubprocessCLITransport` to the daemon, but not a subclass."""
