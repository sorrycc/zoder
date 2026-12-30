# Development

Requires Zig 0.17.1 on macOS or Linux.

## Build and test commands

| Command | Result |
|---|---|
| `zig build` | Debug build in `zig-out/bin` |
| `zig build -Doptimize=small` | Release build |
| `zig build test [-Dtest-filter=...]` | Unit tests, in several processes at a time (`-Dtest-shards=<n>`) |
| `zig build fuzz --fuzz=300K -Dtest-filter="fuzz sse"` | One fuzz target; the others are named `fuzz ...` too |
| `zig build parity` | Comparison with qodercli; needs bun and [qodercli](#the-qodercli-to-compare-with) |
| `zig build shared` | Both programs in one configuration directory: sessions, tasks and credentials; needs bun, python3 and qodercli |
| `zig build rg-diff` | Comparison of Grep and Glob with ripgrep; needs bun |
| `zig build shell-diff` | Comparison of the command parser with the one in qodercli; needs bun and qodercli |
| `zig build schema-diff` | Comparison of the JSON Schema validator with qodercli's Ajv validator; needs bun and qodercli |
| `zig build url-diff` | Comparison of URL and IDNA parsing with WHATWG `new URL`; needs bun |
| `zig build crash` | Kills sessions at random moments and resumes them; needs bun |
| `zig build control` | Tests of the control protocol; needs python3 |
| `zig build protocol` | Tests against fake MCP and OAuth servers; needs python3 |
| `zig build stress-subagents` | Runs hundreds of agents, looks for leaks, and measures how soon a host gets answers |
| `tests/worktree/run.sh [git...]` | Tests of worktrees and of agents in them, in throwaway repositories, with each version of git |
| `zig build worktree-probe && bun tests/worktree/qc.ts` | Whether qodercli cleanup leaves these worktrees alone; needs qodercli |
| `tests/sdk/run-pysdk.sh v1.0.17` | Tests of the Python SDK; needs `PYSDK_DIR` (default `~/Projects/qoder-agent-sdk-python`) |
| `tests/sdk/run-pysdk.sh v1.0.20 --transport zig` | The same through the adapter |
| `node tests/sdk/ts-smoke.mjs` | The TypeScript SDK; needs `TSSDK_DIR` (default `~/Projects/qoder-agent-sdk-typescript`) |
| `bun tests/parity/generate.ts` | Regenerates tool definitions and tables from qodercli; needs bun and qodercli |

## Parity suite

The parity suite runs both programs against the same mock provider and compares
exit codes, output and requests. Intended differences are documented in
[`tests/parity/ALLOWED_DIFFS.md`](../tests/parity/ALLOWED_DIFFS.md).

Run only some scenarios with parts of their names:

```sh
zig build && bun tests/parity/run.ts zig-out/bin/zoder hooks_ bash-timeout
```

What qodercli did is kept in `~/.cache/zoder/parity` and used again as long as
its commit, the scenario, the fixtures and the harness are the same. When a
kept result does not match, qodercli runs again before a difference is
reported. Only one full run goes on at a time; a second one waits for it.

| Variable | Effect |
|---|---|
| `PARITY_CACHE` | `off` runs qodercli every time; a path keeps the results there |
| `PARITY_JOBS` | Scenarios at a time (default: half the CPUs, from 4 to 8) |
| `PARITY_DUMP` | A directory for the normalized results of both sides |
| `PARITY_EXACT` | `1` takes filters as whole names |

### The qodercli to compare with

[`tests/parity/QC_COMMIT`](../tests/parity/QC_COMMIT) names the commit. The
first test that needs it copies it, with its dependencies, from `QC_REPO`
(default `~/Projects/qodercli`) to `~/.cache/zoder/qc-<commit>`; later changes in
that repository do not matter. To move to a newer qodercli, change `QC_COMMIT`,
port what differs, and change the baseline in `ALLOWED_DIFFS.md`. Copies and
kept results of older commits can be deleted at any time.

`QC_DIR=<checkout>` uses that checkout as it is. With local changes in it,
no results are kept.

The tests do not work against the public Qwen Code harness, which uses a
different directory layout (`packages/harness/cli` rather than `packages/cli`).

## Test environment variables

- `ZODER_TEST_TOOLS=1` registers `StubEcho`, a tool for testing the loop, and
  enables the other `ZODER_TEST_*` variables used by the protocol tests.
- `ZODER_FAKE_ROUTES` gives each agent its own file of `--fake-responses`: a
  JSON object mapping prompts, or `main`, to response files.

## CI

[`ci.yml`](../.github/workflows/ci.yml) runs the unit tests on macOS and Linux
for pull requests and pushes to `main`. The other suites run only locally.

## Releasing

On `main`, clean, level with `origin/main` and with CI passed:

```sh
scripts/bump.sh patch   # or minor, major, or a version such as 1.2.0
```

It changes `.version` in `build.zig.zon`, the only place that has it, commits
that, and pushes `main` with the tag `vX.Y.Z`. The version must be a plain
X.Y.Z. Below 0.2.0 the Python SDK logs a warning that the runtime is
unsupported, but still runs.

[`release.yml`](../.github/workflows/release.yml) then checks that the tag is
the version in `build.zig.zon`, runs the unit tests on macOS and Linux, builds
the four binaries, signs and notarizes the two macOS binaries with
[`scripts/sign-macos.sh`](../scripts/sign-macos.sh), packs the four archives
and `SHA256SUMS`, and creates the GitHub release with generated notes.

The `package` job requires five repository secrets and fails rather than
publishing unsigned macOS binaries if any is missing:

| Secret | Purpose |
|---|---|
| `MACOS_CERTIFICATE` | Base64-encoded `.p12` with the Developer ID Application certificate and private key |
| `MACOS_CERTIFICATE_PASSWORD` | Password for the `.p12` file |
| `APPLE_ID` | Apple ID used for notarization |
| `APPLE_TEAM_ID` | Apple Developer Team ID |
| `APPLE_APP_PASSWORD` | App-specific password for `notarytool` |

The current Developer ID Application certificate expires on `2031-01-17`.
Before expiry, export the renewed `.p12` and update `MACOS_CERTIFICATE` (and
`MACOS_CERTIFICATE_PASSWORD` if changed).

If a job fails, there is no release. When notarization does not return
`Accepted`, `scripts/sign-macos.sh` prints the `notarytool log` output before
exiting. Run the failed jobs again if the cause was a temporary Apple service
outage or timeout. If the log points to a signing, credential, or workflow
error, fix it on `main` (or update the affected secret), delete the tag
(`git push origin :vX.Y.Z && git tag -d vX.Y.Z`) and tag the new commit. Do not
move the tag of a published release; make a new version.

To move to another Zig, change the version and both checksums in
[`setup-zig`](../.github/actions/setup-zig/action.yml) too.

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
| `src/goal` | The session's goal: its state, storage, continuation prompts and check-ins |
| `src/agent` | System prompt, AGENTS.md, git context, compaction; subagents, their definitions, background tasks, worktrees, and skills that run in one |
| `src/protocol` | Output frames and the control protocol |
| `src/cli` | Arguments, the headless session and the one behind an SDK |
| `adapters` | Transports for the SDKs |
