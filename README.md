# zoder

> [!NOTE]
> This repository is an experiment. Expect breaking changes, and do not rely on it for production use.

zoder is the Zig version of qodercli, shipped as a single binary. It currently supports headless use: scripts, CI, evaluations and the Agent SDKs. A terminal UI is planned. It behaves like qodercli in `-p` mode and shares configuration and sessions with it, under the command `zoder` so both can be installed side by side.

qodercli's source is available in [Qwen Code](https://github.com/QwenLM/qwen-code/tree/main/packages/harness) under `packages/harness`, its open-source version.

## Features

- Agent loop, configuration, four model protocols (`openai`, `openai-responses`, `anthropic`, `gemini`), and all output formats
- Built-in file, search, shell, web, task, goal, scheduling, skill, subagent, workflow (`Workflow`), worktree (`EnterWorktree`/`ExitWorktree`), and plan-mode tools
- Permission rules and modes, including `plan` mode
- Saved sessions shared with qodercli and context compaction
- Agent SDK control protocol, MCP servers with OAuth, hooks, skills, named workflows, instruction files, output styles, and subagents (background runs and git worktrees)

Flags that require unimplemented features fail with a message.

## Install

On macOS 15 or later, or Linux, on arm64 or x64:

```sh
curl -fsSL https://raw.githubusercontent.com/sorrycc/zoder/main/install.sh | sh
```

This downloads the latest [release](https://github.com/sorrycc/zoder/releases), checks its SHA-256 and puts `zoder` in `~/.local/bin`. To choose the version or the directory:

```sh
curl -fsSL https://raw.githubusercontent.com/sorrycc/zoder/main/install.sh | sh -s -- --version X.Y.Z --dir ~/bin
```

You can also download an archive from the releases page, check it against `SHA256SUMS`, and unpack it yourself. macOS releases after v0.1.0 are signed and notarized; because a single binary cannot carry a stapled ticket, the first run may need network access for Gatekeeper to check notarization online.

For v0.1.0 only (which was not notarized), allow a browser-downloaded binary before running it:

```sh
xattr -d com.apple.quarantine zoder
```

## Build

Requires Zig 0.17.1 on macOS or Linux.

```sh
zig build                      # Debug build in zig-out/bin/zoder
zig build -Doptimize=small     # Release build
zig build test                 # Unit tests (filter with -Dtest-filter=...)
```

## Usage

Configure models under `providers` in `~/.qoder/settings.json`:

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

`protocol` is `openai` (Chat Completions, the default), `openai-responses`, `anthropic` or `gemini`.

```sh
zoder --list-models
zoder -p "say hi" -m my/some-model
git diff | zoder -p "review this" -m my/some-model -o json
zoder -p "fix the failing test" --allowed-tools "Bash(npm test *)" --permission-mode accept_edits
```

Run `zoder --help` or see [docs/usage.md](docs/usage.md) for all flags and options.

| Exit code | Meaning |
|---|---|
| 0 | Success |
| 1 | The run or the arguments failed |
| 42 | No input, no usable model, no such session, or no such working directory |
| 129, 130, 143 | Stopped by SIGHUP, SIGINT, SIGTERM |

## Permissions

Plain `-p` mode has no interactive prompt, so any action that would ask for confirmation is denied. By default, the agent can read the working directory and run read-only commands. Allow more with `--allowed-tools`, `permissions` in settings, a permission mode such as `accept_edits`, or `--yolo` (see [docs/usage.md](docs/usage.md#plan-mode) for `plan` mode).

Rules in a project's own settings apply as well, and project-configured hooks and MCP servers run automatically (stderr names them). Do not run `zoder` in a repository you do not trust.

## Agent SDKs

An SDK spawns one `zoder` process per session and communicates over stdin and stdout. See [docs/usage.md](docs/usage.md#agent-sdks) for supported protocol features and `--permission-prompt-tool stdio`.

| SDK | Configuration |
|---|---|
| Python, up to v1.0.17 | `QoderAgentOptions(cli_path=".../zoder")` |
| Python, v1.0.18 and later | [`adapters/python`](adapters/python/zoder_transport.py), a small transport adapter |
| TypeScript | [`adapters/typescript`](adapters/typescript/zoder-transport.ts), a transport adapter |

## Size and speed

Measured from a `zig build -Doptimize=small` release build on an Apple silicon Mac, compared with qodercli 1.2.2 (`--version` time is the median of warm runs, ignoring the first run):

| | zoder | qodercli 1.2.2 |
|---|---|---|
| Binary | 3.3 MB | 185 MB |
| `--version` | 3.4 ms | 110 ms |
| Peak memory, `--version` | 2.1 MB | about 150 MB |

## Documentation

- [docs/usage.md](docs/usage.md): CLI options, plan mode, data directories, environment variables, PDF and images, MCP and OAuth, hooks, skills, workflows, instruction files, output styles, subagents, worktrees, and SDK details
- [docs/development.md](docs/development.md): build and test commands, parity suite, test environment variables, and source layout
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md): code taken from other projects

## License

zoder is released under the [MIT License](LICENSE). Some files come from other projects and keep their own licenses, including Apache-2.0; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
