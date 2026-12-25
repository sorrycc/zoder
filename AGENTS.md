# Working on zoder

zoder is a headless qodercli in Zig 0.17.1. qodercli ("QC") is the reference:
same output, requests, messages and exit codes, unless
`tests/parity/ALLOWED_DIFFS.md` gives a reason.

## Tests

Run the smallest check that can fail, and the full one when it counts.

| When | What |
|---|---|
| While working | `zig build test -Dtest-filter="<part of a test name>"` |
| Before the commit | `zig build test`, once, and the related parity scenarios |
| After review fixes, or a rebase that brought in commits | The same, once, after the last change |
| Nothing changed since they passed | Nothing: use that result |

- Related scenarios: `zig build && bun tests/parity/run.ts zig-out/bin/zoder <filter>...`.
  A filter is a part of a scenario name in `tests/parity/scenarios.ts`.
- Do not run the full `zig build parity` in a task unless it asks for it. It
  runs on main after a batch of tasks.
- Read the whole output of a failed run before running it again.
- Tests run at the same time in several processes: no fixed ports or shared
  paths, use `testing.tmpDir`. A test that waits needs a short time; to show
  that something does not wait for a process, let that outlast the limit by a
  second, not by twenty.

## qodercli

- Tests use the commit in `tests/parity/QC_COMMIT`, from a copy in
  `~/.cache/zoder` that they make themselves. Do not clone it again.
- Read QC sources there too: `~/.cache/zoder/qc-<first 12 digits>/packages`.
  Never change that copy, nor `~/Projects/qodercli`, which moves on.
- A newer QC is a task of its own: change `QC_COMMIT`, and the baseline in
  `ALLOWED_DIFFS.md`, together with the port.

## Where things are

Each file starts with a `//!` comment that says what it does and which QC files
it follows. Read those first (`grep -m5 '^//!' src/<dir>/*.zig`), then search
for the function. The big files are 1000 to 2300 lines: read the part you need.

| To change | Look at |
|---|---|
| Startup, wiring of services | `src/main.zig` |
| A run with `-p`; `init`, `result`, exit code | `src/cli/headless.zig` |
| The Agent SDK session | `src/cli/control_session.zig`, `src/protocol/Control.zig` |
| Arguments | `src/cli/` |
| Output frames | `src/protocol/` |
| The loop of model and tools | `src/runtime/Turn.zig` |
| Interfaces between directories | `src/runtime/contracts.zig` |
| Background commands and agents | `src/runtime/tasks.zig` |
| How every tool call runs | `src/tools/executor.zig` |
| One tool | `src/tools/<tool>.zig`, `src/tools/Host.zig` |
| Tool descriptions and schemas | `src/tools/definitions.json`, generated: `bun tests/parity/generate.ts tools` |
| Permissions | `src/permission/Engine.zig`; commands: `src/permission/shell/` |
| Hooks | `src/hooks/Engine.zig`, `merge.zig`, `output.zig` |
| Requests, retries, protocols | `src/model/`, `src/model/wire/` |
| Settings, providers | `src/config/` |
| Transcripts, resuming | `src/session/` |
| Compaction | `src/agent/compact.zig` |
| Subagents | `src/agent/subagent.zig` |
| AGENTS.md and rules | `src/agent/instructions.zig`, `jit_instructions.zig` |

`src/root.zig` lists the modules; tests of a file are in it, or in `*_test.zig`
next to it. More commands: `docs/development.md`.
