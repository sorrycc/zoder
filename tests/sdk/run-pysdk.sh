#!/bin/sh
# Runs tests of the Qoder Agent SDK for Python against this build.
#
#   tests/sdk/run-pysdk.sh v1.0.17 [--transport zig] [-k filter]
#
# PYSDK_DIR is a checkout of the SDK (default ~/Projects/qoder-agent-sdk-python).
# It is only read; the wanted version is copied to .zig-cache/pysdk. The first
# run installs the SDK's dependencies into an environment of their own there.
cd "$(dirname "$0")/../.." || exit 1
exec python3 tests/sdk/run_pysdk.py "$@"
