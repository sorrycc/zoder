# Development

Requires Zig 0.17.1 on macOS or Linux.

## Build and test commands

| Command | Result |
|---|---|
| `zig build` | Debug build in `zig-out/bin` |
| `zig build -Doptimize=small` | Release build |
| `zig build test [-Dtest-filter=...]` | Unit tests |
| `zig build test --fuzz=300K -Dtest-filter="fuzz sse"` | One fuzz target; the others are named `fuzz ...` too |
| `zig build parity` | Comparison with qodercli; needs bun and `QC_DIR` (default `~/Projects/qodercli`) |
| `zig build shared` | Both programs in one configuration directory: sessions, tasks and credentials; needs bun, python3 and `QC_DIR` |
| `zig build rg-diff` | Comparison of Grep and Glob with ripgrep; needs bun |
| `zig build shell-diff` | Comparison of the command parser with the one in qodercli; needs bun and `QC_DIR` |
| `zig build crash` | Kills sessions at random moments and resumes them; needs bun |
| `zig build control` | Tests of the control protocol; needs python3 |
| `zig build protocol` | Tests against fake MCP and OAuth servers; needs python3 |
| `zig build stress-subagents` | Runs hundreds of agents, looks for leaks, and measures how soon a host gets answers |
| `tests/worktree/run.sh [git...]` | Tests of worktrees and of agents in them, in throwaway repositories, with each version of git |
| `zig build worktree-probe && bun tests/worktree/qc.ts` | Whether qodercli cleanup leaves these worktrees alone; needs `QC_DIR` |
| `tests/sdk/run-pysdk.sh v1.0.17` | Tests of the Python SDK; needs `PYSDK_DIR` (default `~/Projects/qoder-agent-sdk-python`) |
| `tests/sdk/run-pysdk.sh v1.0.20 --transport zig` | The same through the adapter |
| `node tests/sdk/ts-smoke.mjs` | The TypeScript SDK; needs `TSSDK_DIR` (default `~/Projects/qoder-agent-sdk-typescript`) |
| `bun tests/parity/generate.ts` | Regenerates tool definitions and tables from qodercli; needs bun and `QC_DIR` |

## Parity suite

The parity suite runs both programs against the same mock provider and compares
exit codes, output and requests. Intended differences are documented in
[`tests/parity/ALLOWED_DIFFS.md`](../tests/parity/ALLOWED_DIFFS.md).

The parity tests require a qodercli checkout specified through `QC_DIR` (default
`~/Projects/qodercli`). They do not work against the public Qwen Code harness,
which uses a different directory layout (`packages/harness/cli` rather than
`packages/cli`).

## Test environment variables

- `ZODER_TEST_TOOLS=1` registers `StubEcho`, a tool for testing the loop, and
  enables the other `ZODER_TEST_*` variables used by the protocol tests.
- `ZODER_FAKE_ROUTES` gives each agent its own file of `--fake-responses`: a
  JSON object mapping prompts, or `main`, to response files.

## Source layout

| Directory | Contents |
|---|---|
| `src/base` | Helpers without dependencies; `git.zig` runs git |
| `src/config` | Paths, settings layers, providers |
| `src/model` | Requests, streaming, retries; `wire/` has the protocols |
| `src/runtime` | Event loop, shared interfaces, the Turn state machine |
| `src/tools` | The executor and the tools; `search/` walks and searches, `shell/` runs processes |
| `src/permission` | Rules, paths and modes; `shell/` analyzes commands |
| `src/session` | Transcripts, resuming, choosing a session |
| `src/hooks` | Commands, HTTP requests, prompts and callbacks that run at certain events |
| `src/mcp` | The client for MCP servers, their tools; `oauth/` signs in |
| `src/skills` | Reads, lists and runs skills |
| `src/agent` | System prompt, AGENTS.md, git context, compaction; subagents, their definitions, background tasks, worktrees, and skills that run in one |
| `src/protocol` | Output frames and the control protocol |
| `src/cli` | Arguments, the headless session and the one behind an SDK |
| `adapters` | Transports for the SDKs |
