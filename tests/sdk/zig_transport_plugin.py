"""pytest plugin: gives every session of the SDK's own tests a ZoderCLITransport."""

import functools
import importlib

import qoder_agent_sdk
import qoder_agent_sdk.client as client_module
from zoder_transport import ZoderCLITransport

# The package exports a function with the name of this module.
query_module = importlib.import_module("qoder_agent_sdk.query")

_init = client_module.QoderSDKClient.__init__
_query = query_module.query


@functools.wraps(_init)
def init(self, options=None, transport=None):
    if transport is None and options is not None:
        transport = ZoderCLITransport(prompt="", options=options)
    _init(self, options, transport)


@functools.wraps(_query)
def query(*, prompt, options=None, transport=None):
    if transport is None and options is not None:
        transport = ZoderCLITransport(prompt=prompt, options=options)
    return _query(prompt=prompt, options=options, transport=transport)


client_module.QoderSDKClient.__init__ = init
query_module.query = query
qoder_agent_sdk.query = query
