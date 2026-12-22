# qodercli-zig

A headless qodercli in Zig: one small binary for scripts, CI, evaluations and
the Agent SDK. It behaves like qodercli in `-p` mode and has no terminal UI.

**Status: phase 1 of 5.** The agent loop, configuration, four model protocols
and all output formats work. There are no real tools, permissions, saved
sessions, MCP, hooks, skills or subagents yet; flags that need them fail with a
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
```

`--help` lists the options.

| Exit code | Meaning |
|---|---|
| 0 | Success |
| 1 | The run or the arguments failed |
| 42 | No input, or no usable model |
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

The parity suite runs both programs against the same mock provider and compares
exit codes, output and requests. Intended differences are in
[`tests/parity/ALLOWED_DIFFS.md`](tests/parity/ALLOWED_DIFFS.md).

`QODERCLI_ZIG_TEST_TOOLS=1` registers `StubEcho`, a tool for testing the loop.

## Size and speed

Release build on an Apple silicon Mac, next to the figures for qodercli 1.2.2:

| | qodercli-zig | qodercli |
|---|---|---|
| Binary | 0.9 MB | 185 MB |
| `--version` | under 10 ms | 110 ms |
| Peak memory, `--version` | 1.9 MB | about 150 MB |

## Layout

| Directory | Contents |
|---|---|
| `src/base` | Helpers without dependencies; `git.zig` runs git |
| `src/config` | Paths, settings layers, providers |
| `src/model` | Requests, streaming, retries; `wire/` has the protocols |
| `src/runtime` | Event loop, shared interfaces, the Turn state machine |
| `src/tools`, `src/hooks`, `src/session` | First versions of what later phases fill in |
| `src/agent` | System prompt, AGENTS.md, git context |
| `src/protocol` | Output frames |
| `src/cli` | Arguments and the headless session |

Code taken from other projects is listed in
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
