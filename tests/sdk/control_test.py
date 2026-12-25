"""Tests of the control protocol without an SDK.

    python3 tests/sdk/control_test.py [--binary=PATH] [group or test name...]

Build the program first. Cases run in parallel; each has its own process.
"""

import concurrent.futures
import importlib
import os
import sys
import time

for argument in sys.argv[1:]:
    if argument.startswith("--binary="):
        os.environ["ZIG_SDK_BIN"] = os.path.abspath(argument[9:])
        sys.argv.remove(argument)

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from harness import BINARY, FakeModel  # noqa: E402

GROUPS = ("basic", "turns", "permission", "hooks", "policy", "sdk_mcp", "skills", "agents", "background", "oauth", "sighup", "goal")
WORKERS = 6
# For the whole run; a case that hangs must not block the report.
LIMIT = 55


def main(groups=GROUPS, prefix="cases_"):
    wanted = sys.argv[1:]
    if not os.path.exists(BINARY):
        sys.exit("%s is missing; run `zig build` first" % BINARY)
    cases = []
    for group in groups:
        try:
            module = importlib.import_module(prefix + group)
        except ModuleNotFoundError as e:
            if e.name != prefix + group:
                raise
            if group in wanted:
                sys.exit("there is no group " + group)
            continue
        for name, function in vars(module).items():
            if name.startswith("test_") and (not wanted or group in wanted or name in wanted):
                cases.append((group + "." + name[5:], function))
    if not cases:
        sys.exit("no test matches")
    model = FakeModel()
    failed = 0
    started = time.monotonic()

    def run(case):
        begin = time.monotonic()
        try:
            case[1](model)
            return case[0], None, time.monotonic() - begin
        except Exception as e:  # noqa: BLE001 - every failure is reported
            return case[0], "%s: %s" % (type(e).__name__, e), time.monotonic() - begin

    pool = concurrent.futures.ThreadPoolExecutor(WORKERS)
    pending = {pool.submit(run, case): case[0] for case in cases}
    try:
        for done in concurrent.futures.as_completed(pending, timeout=LIMIT):
            name, problem, seconds = done.result()
            del pending[done]
            if problem or seconds > 8:
                print("%s %s (%.1f s)%s" % ("FAIL" if problem else "slow", name, seconds, "\n  " + problem if problem else ""), flush=True)
            failed += problem is not None
    except concurrent.futures.TimeoutError:
        for name in pending.values():
            print("FAIL %s: not finished after %d s" % (name, LIMIT))
        failed += len(pending)
    print("%d passed, %d failed, %.1f s" % (len(cases) - failed, failed, time.monotonic() - started))
    sys.stdout.flush()
    os._exit(1 if failed else 0)  # model threads may still be sleeping


if __name__ == "__main__":
    main()
