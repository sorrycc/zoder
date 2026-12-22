# qodercli-zig

A headless qodercli in Zig: one small binary for scripts, CI, evaluations and
the Agent SDK. It behaves like qodercli in `-p` mode and has no terminal UI.

**Status: phase 2 of 5.** The agent loop, configuration, four model protocols,
all output formats, the tools Read, Write, Edit, Glob, Grep, Bash and TaskStop,
permissions, saved sessions and compaction work. There is no SDK control
protocol, MCP, hooks, skills or subagents yet; flags that need them fail with a
message.

## Use

Models come from `settings.providers` in `~/.qoder/settings.json`:

```json
{
  "providers": {
    "my": {
      "protocol": "anthropic",
      "baseUrl": "https://api.example.com",
      "apiKey": "${MY_API_KEY}",
      "models": [{ "model": "some-model" }]
    }
  }
}
```

`protocol` is `openai` (Chat Completions, the default), `openai-responses`,
`anthropic` or `gemini`.

```sh
qodercli-zig -p "say hi" -m my/some-model
git diff | qodercli-zig -p "review this" -m my/some-model -o json
qodercli-zig -p --input-format stream-json -o stream-json -m my/some-model
qodercli-zig -p "fix the failing test" --allowed-tools "Bash(npm test *)" --permission-mode accept_edits
qodercli-zig -p "now commit it" --continue --yolo
```

`--help` lists the options.

Nobody can answer a permission question in this mode, so whatever would need
one is denied: by default the agent can read the working directory and run
read-only commands. Allow more with `--allowed-tools`, `permissions` in the
settings, or a permission mode. Rules in a project's own settings count too, so
do not run it in a repository you do not trust.

Sessions, long tool output and saved rules are in `~/.qodercli-zig`
(`QODERCLI_ZIG_HOME` moves it); `~/.qoder` is only read.

| Exit code | Meaning |
|---|---|
| 0 | Success |
| 1 | The run or the arguments failed |
| 42 | No input, no usable model, or no such session |
| 130, 143 | Stopped by SIGINT, SIGTERM |

## Build

Needs Zig 0.17.1 on macOS or Linux.

| Command | Result |
|---|---|
| `zig build` | Debug build in `zig-out/bin` |
| `zig build -Doptimize=small` | Release build |
| `zig build test [-Dtest-filter=...]` | Unit tests |
| `zig build test --fuzz=300K -Dtest-filter="fuzz sse"` | One fuzz target; the others are named `fuzz ...` too |
| `zig build parity` | Comparison with qodercli; needs bun and `QC_DIR` (default `~/Projects/qodercli`) |
| `zig build rg-diff` | Comparison of Grep and Glob with ripgrep |
| `zig build shell-diff` | Comparison of the command parser with the one in qodercli |
| `zig build crash` | Kills sessions at random moments and resumes them |
| `bun tests/parity/generate.ts` | Regenerates tool definitions and tables from qodercli |

The parity suite runs both programs against the same mock provider and compares
exit codes, output and requests. Intended differences are in
[`tests/parity/ALLOWED_DIFFS.md`](tests/parity/ALLOWED_DIFFS.md).

`QODERCLI_ZIG_TEST_TOOLS=1` registers `StubEcho`, a tool for testing the loop.

## Size and speed

Release build on an Apple silicon Mac, next to the figures for qodercli 1.2.2:

| | qodercli-zig | qodercli |
|---|---|---|
| Binary | 1.4 MB | 185 MB |
| `--version` | under 10 ms | 110 ms |
| Peak memory, `--version` | 1.9 MB | about 150 MB |

## Layout

| Directory | Contents |
|---|---|
| `src/base` | Helpers without dependencies; `git.zig` runs git |
| `src/config` | Paths, settings layers, providers |
| `src/model` | Requests, streaming, retries; `wire/` has the protocols |
| `src/runtime` | Event loop, shared interfaces, the Turn state machine |
| `src/tools` | The executor and the tools; `search/` walks and searches, `shell/` runs processes |
| `src/permission` | Rules, paths and modes; `shell/` analyzes commands |
| `src/session` | Transcripts, resuming, choosing a session |
| `src/hooks` | An engine without hooks, for phase 4 to fill in |
| `src/agent` | System prompt, AGENTS.md, git context, compaction |
| `src/protocol` | Output frames |
| `src/cli` | Arguments and the headless session |

Code taken from other projects is listed in
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
