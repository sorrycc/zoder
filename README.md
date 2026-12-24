# zoder

A headless rewrite of qodercli in Zig: one small binary for scripts, CI,
evaluations and the Agent SDK. It behaves like qodercli in `-p` mode, uses the
same configuration and sessions, and has no terminal UI. The command is `zoder`,
so both can be installed.

**Status: all 5 phases are done.** The agent loop, configuration, four model
protocols, all output formats, the tools Read, Write, Edit, NotebookEdit, Glob,
Grep, Bash, WebFetch, Skill, TaskCreate, TaskGet, TaskList, TaskUpdate,
TaskStop, Agent, and (with an SDK or `--permission-prompt-tool`) EnterPlanMode
and ExitPlanMode, permissions (including `plan` mode), saved sessions,
compaction, the control protocol of the Agent SDKs, MCP servers with OAuth,
hooks, skills and subagents, also in the background and in git worktrees, work.
Flags that need what is missing fail with a message.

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
zoder --list-models
zoder -p "say hi" -m my/some-model
git diff | zoder -p "review this" -m my/some-model -o json
zoder -p --input-format stream-json -o stream-json -m my/some-model
zoder -p "plan how to fix src/sum.js" --permission-mode plan
zoder -p "fix the failing test" --allowed-tools "Bash(npm test *)" --permission-mode accept_edits
zoder -p "now commit it" --continue --yolo -n "release prep"
zoder --list-sessions
zoder --delete-session 1
```

`--help` lists the options, including `--list-models`,
`--max-model-request-retries <count>` (or `general.maxAttempts` in settings),
`-n`/`--name <name>`, and `--delete-session <index>`.

Nobody can answer a permission question in plain `-p` mode, so whatever would
need one is denied: by default the agent can read the working directory and run
read-only commands. With `--permission-mode plan` (or `general.defaultPermissionMode: "plan"`),
project files cannot be modified and non-read-only commands, non-read-only MCP
tools and `Agent` are refused even when allow rules or `--allowed-tools` name
them; only the session plan file below `~/.qoder/plans/` may be written.
Allow more in other modes with `--allowed-tools`, `permissions` in the settings,
or a permission mode (`--yolo` overrides `--permission-mode plan`). Rules in a
project's own settings count too, and the hooks and MCP servers that a project
configures run by themselves (stderr names them), so do not run it in a
repository you do not trust.

Sessions, task lists, plan files, saved rules and credentials for MCP servers
are in `~/.qoder` (`QODER_CONFIG_DIR` or `--config-dir` moves it), where qodercli
has them, too:

- Either program lists and resumes the sessions of the other. `--continue` takes
  the latest one, whoever wrote it. Do not use one session in both at the same
  time: qodercli does not look at the lock that keeps two `zoder` processes apart.
- `--delete-session` also deletes sessions of qodercli. It refuses while one is
  registered as open there, and for five minutes after a change to a session that
  `zoder` never opened.
- A session that used a model of a Qoder account goes on with the model in the
  settings, because such models are not available here.
- Rules that an SDK host saves go to `permissions` in `~/.qoder/settings.json`,
  or in `.qoder/settings.json` and `.qoder/settings.local.json` of the project.
  The rest of the file stays as it is, with its comments. Rules for a file that
  the run does not read last until its end: for a project in the home directory,
  or with `--setting-sources`.

Versions that were called `qodercli-zig` kept all this in `~/.qodercli-zig`. That
directory and the variables `QODERCLI_ZIG_*` are not used any more, and nothing
is moved from there.

`QODER_SHELL_PREFIX` (or `CLAUDE_CODE_SHELL_PREFIX` when the former is unset)
wraps Bash commands, embedded skill shell commands, POSIX shell command hooks
and stdio MCP servers; project `.qoder/.env` and `settings.json` `env` cannot
set or override it.
Reading `.pdf` files uses Poppler (`pdfinfo`, plus `pdftoppm` for vision models
and `pdftotext` otherwise) when installed.
PNG images over 2000 px or 3.75 MiB (up to 64 MiB source) are scaled with a box
filter and sent as baseline JPEG (within ~150 KB for MCP tool results); JPEG,
WebP, GIF, and interlaced or over-8000x8000 PNGs are sent unchanged within
3.75 MiB and refused above it (except oversized animated GIF/WebP/APNG whose
first frame fits).

| Exit code | Meaning |
|---|---|
| 0 | Success |
| 1 | The run or the arguments failed |
| 42 | No input, no usable model, no such session, or no such working directory |
| 129, 130, 143 | Stopped by SIGHUP, SIGINT, SIGTERM |

## MCP servers, hooks and skills

They are configured as for qodercli, and the same files are read: `mcpServers`
and `hooks` in the settings, `.mcp.json`, `--mcp-config`, `SKILL.md` files in
`.qoder/skills`, `AGENTS.md` and `AGENTS.local.md` (in the working directory,
additional directories from `--add-dir` and `permissions.additionalDirectories`,
and subdirectories loaded on demand when reading or `@`-mentioning files there),
instruction rules in `~/.qoder/rules` and `.qoder/rules`, and output style
Markdown files in `~/.qoder/output-styles` and `.qoder/output-styles` (selected
with `--output-style`, `outputStyle`, or `general.outputStyle`, plus the
built-in `default`, `Explanatory` and `Learning` styles).

Tools of MCP servers are listed by name only; the model asks for the details of
those that it needs. `"mcp": {"lazyLoad": false}` declares all of them at once.
Prompts of servers that declare the `prompts` capability run as
`/mcp__<server>__<prompt>` slash commands.

A server that wants OAuth shows up as `needs-auth`. Sign in once from a terminal:

```sh
zoder mcp login tracker     # opens the browser, or takes a pasted address
zoder mcp status
zoder mcp logout tracker
```

Tokens are in `~/.qoder/mcp-oauth-tokens.json`, readable only by you, and are
refreshed when needed. A sign-in counts for qodercli, too, and so does signing
out. Credentials that qodercli encrypts (`QODER_FORCE_ENCRYPTED_FILE_STORAGE`)
cannot be used. In CI, set an `Authorization` header with `headers`, or bring
along a directory that is signed in.

Hooks of these events run: SessionStart, SessionEnd, UserPromptSubmit,
PreToolUse, PostToolUse, PostToolUseFailure, PermissionRequest, Notification,
PreCompact, PostCompact, Stop, StopFailure, SubagentStart, SubagentStop,
TaskCreated and TaskCompleted. A hook is a command, an HTTP request, a prompt
or, in an SDK program, a callback. Hooks of `type: "agent"` are not implemented
yet: every unloadable hook is reported on stderr with its event, layer or file,
and reason, and while hooks are enabled a matching synchronous `type: "agent"`
hook fails closed on blocking events instead of letting guarded calls through.

A skill with `context: fork` runs in an agent of its own, and only its answer
comes back. When you start it with `/name`, that answer is the result.

## Subagents

The model can start `general-purpose`, `Explore` and `Plan`, and agents from
Markdown files in `~/.qoder/agents` and `.qoder/agents`:

```markdown
---
name: reviewer
description: Reviews a change and lists what is wrong with it
tools: Read, Grep, Glob, Bash
maxTurns: 30
---
You review code. Report only what you are sure of.
```

`model`, `effort`, `disallowedTools`, `permissionMode`, `timeoutMins`,
`temperature`, `background` and `isolation` work, too. So do `skills` (the agent
starts with their text), `mcpServers` (names of servers, or servers that only
this agent sees) and `hooks` (`Stop` is the end of the agent).

`--agents '{"name": {"description": "…", "prompt": "…"}}'` adds types for one
run, and an SDK program can define its own. `--agent name`, or `agent` in the
settings, makes the main conversation an agent of that type: it gets the prompt,
the tools and the model of the definition.

Agents run in the background unless the model asks for the result at once, and
the model gets a turn when one has finished. An interrupt does not stop them;
`TaskStop` and `stop_task` do. One that leaves a command running goes on by
itself when that ends. With `QODER_AGENT_TEAMS=1` there is a `SendMessage` tool:
it writes to an agent, which goes on where it was, also after `--resume`.

After the last turn the program waits up to ten minutes for agents and commands,
then stops them. `QODERCLI_PRINT_BG_WAIT_CEILING_MS` changes that; 0 waits for
as long as it takes. `QODER_ENABLE_AGENT_SESSIONS=0` keeps every agent in the
foreground.

At most 20 agents run at once (`QODER_CLI_MAX_CONCURRENT_SUBAGENTS`), and agents
cannot start others unless `QODER_CLI_MAX_SUBAGENT_SPAWN_DEPTH` is more than 1.
Stream-json output has the calls of agents and their results;
`--forward-subagent-text` adds what they say and think. Their conversations are
next to that of the session, in `subagents/`.

### Worktrees

With `isolation: worktree`, in the definition or in the call, an agent gets a git
worktree and a branch of its own in `.qoder/worktrees` of the main checkout, as
with qodercli. It starts from the default branch of `origin`; with
`"worktree": {"baseRef": "head"}` in the settings from your `HEAD`. Changes that
are not committed are not there.

When the agent leaves nothing behind, the worktree and the branch are removed.
Otherwise they stay for good, and the result names them: merge the branch, then
`git worktree remove <path>`. A worktree with changes, or one that cannot be
checked, is never deleted, and those of qodercli or yours are never touched. Put
`.qoder/worktrees/` into `.gitignore`; the program does not do that for you.

This protects against mistakes and is not a sandbox: Write and Edit cannot leave
the worktree for your checkout, but a command in Bash or an MCP server can. MCP
servers are shared with the session and work in the original directory.

## Agent SDKs

An SDK starts one process per session and talks to it over stdin and stdout.
Turns, interrupts, permission callbacks, hooks, skills, agents, MCP servers with
their sign-in, also those inside the SDK program, and `resolve_model` work.
Models come from the settings above or from `resolve_model`; the Qoder account that the SDKs ask for is not used, so
`qodercli_auth()` is enough.

| SDK | How |
|---|---|
| Python, up to v1.0.17 | `QoderAgentOptions(cli_path=".../zoder")` |
| Python, v1.0.18 and later | [`adapters/python`](adapters/python/zoder_transport.py), a transport of a few lines |
| TypeScript | [`adapters/typescript`](adapters/typescript/zoder-transport.ts), a transport |

Requests and options that are not supported fail at once with a message.

Without an SDK, `--permission-prompt-tool stdio` opens the same channel for
permission questions. Plain `--input-format stream-json` stays as it was: one
line after the other, and nobody to ask.

## Build

Needs Zig 0.17.1 on macOS or Linux.

| Command | Result |
|---|---|
| `zig build` | Debug build in `zig-out/bin` |
| `zig build -Doptimize=small` | Release build |
| `zig build test [-Dtest-filter=...]` | Unit tests |
| `zig build test --fuzz=300K -Dtest-filter="fuzz sse"` | One fuzz target; the others are named `fuzz ...` too |
| `zig build parity` | Comparison with qodercli; needs bun and `QC_DIR` (default `~/Projects/qodercli`) |
| `zig build shared` | Both programs in one configuration directory: sessions, tasks and credentials; needs bun, python3 and `QC_DIR` |
| `zig build rg-diff` | Comparison of Grep and Glob with ripgrep |
| `zig build shell-diff` | Comparison of the command parser with the one in qodercli |
| `zig build crash` | Kills sessions at random moments and resumes them |
| `zig build control` | Tests of the control protocol; needs python3 |
| `zig build protocol` | Tests against fake MCP and OAuth servers; needs python3 |
| `zig build stress-subagents` | Runs hundreds of agents, looks for leaks, and measures how soon a host gets answers |
| `tests/worktree/run.sh [git...]` | Tests of worktrees and of agents in them, in throwaway repositories, with each version of git |
| `zig build worktree-probe && bun tests/worktree/qc.ts` | Whether the cleanup of qodercli leaves these worktrees alone; needs `QC_DIR` |
| `tests/sdk/run-pysdk.sh v1.0.17` | Tests of the Python SDK; needs `PYSDK_DIR` (default `~/Projects/qoder-agent-sdk-python`) |
| `tests/sdk/run-pysdk.sh v1.0.20 --transport zig` | The same through the adapter |
| `node tests/sdk/ts-smoke.mjs` | The TypeScript SDK; needs `TSSDK_DIR` (default `~/Projects/qoder-agent-sdk-typescript`) |
| `bun tests/parity/generate.ts` | Regenerates tool definitions and tables from qodercli |

The parity suite runs both programs against the same mock provider and compares
exit codes, output and requests. Intended differences are in
[`tests/parity/ALLOWED_DIFFS.md`](tests/parity/ALLOWED_DIFFS.md).

`ZODER_TEST_TOOLS=1` registers `StubEcho`, a tool for testing the loop, and
enables the other `ZODER_TEST_*` variables that the protocol tests use.
`ZODER_FAKE_ROUTES` gives each agent its own file of `--fake-responses`: a JSON
object from prompts, or `main`, to files.

## Size and speed

Release build on an Apple silicon Mac, next to the figures for qodercli 1.2.2:

| | zoder | qodercli |
|---|---|---|
| Binary | 2.1 MB | 185 MB |
| `--version` | under 10 ms | 110 ms |
| Peak memory, `--version` | 2.0 MB | about 150 MB |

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
| `src/hooks` | Commands, HTTP requests, prompts and callbacks that run at certain events |
| `src/mcp` | The client for MCP servers, their tools; `oauth/` signs in |
| `src/skills` | Reads, lists and runs skills |
| `src/agent` | System prompt, AGENTS.md, git context, compaction; subagents, their definitions, background tasks, worktrees, and skills that run in one |
| `src/protocol` | Output frames and the control protocol |
| `src/cli` | Arguments, the headless session and the one behind an SDK |
| `adapters` | Transports for the SDKs |

Code taken from other projects is listed in
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
