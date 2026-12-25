# Usage reference

This document covers CLI options, permissions, shared data directories,
environment variables, media handling, MCP servers, hooks, skills, workflows,
instruction files, subagents, worktrees, and Agent SDK integration.

## CLI examples and tools

Additional examples beyond [README.md](../README.md):

```sh
zoder -p --input-format stream-json -o stream-json -m my/some-model
zoder -p "plan how to fix src/sum.js" --permission-mode plan
zoder -p "now commit it" --continue --yolo -n "release prep"
zoder --list-sessions
zoder --delete-session 1
```

`--help` lists all options, including `--list-models`,
`--max-model-request-retries <count>` (or `general.maxAttempts` in settings),
`-n`/`--name <name>`, and `--delete-session <index>`. Flags that require
unimplemented features fail with a message.

Built-in tools are `Read`, `Write`, `Edit`, `NotebookEdit`, `Glob`, `Grep`,
`Bash`, `Monitor`, `WebFetch`, `Skill`, `TaskCreate`, `TaskGet`, `TaskList`,
`TaskUpdate`, `TaskStop`, `CreateGoal`, `GetGoal`, `UpdateGoal`, `CronCreate`,
`CronDelete`, `CronList`, `ScheduleWakeup`, `Agent`, `Workflow`, and (with an
SDK or `--permission-prompt-tool`) `EnterPlanMode` and `ExitPlanMode`.

The `/goal` slash command works in `-p` and `stream-json` sessions (including
after `--resume`): `/goal <objective> [--turns <number>]` (or `/goal set ...`)
starts a persistent goal (preserving multi-line objectives), `/goal` or
`/goal status` shows its state, `/goal pause` pauses it, `/goal resume`
reactivates a paused or blocked goal (extending an exhausted turn budget and
restoring plan mode if it was active, even when resuming with `--yolo`, skipped
only in `dontAsk` mode), and `/goal clear` removes it. Direct `/goal` actions
(`/goal`, `status`, `pause`, `clear`) run without triggering `UserPromptSubmit`
hooks.

`CronCreate`, `CronDelete`, `CronList`, `ScheduleWakeup`, and the built-in
`/loop` skill run session-only timers in long-lived `--input-format stream-json`
and Agent SDK sessions. Cron fires that come due while a turn is running are
deferred until idle and merged into one fire, and a wakeup waits until the turn
finishes instead of interrupting it. In a worktree session, `.qoder/loop.md` is
read from the active worktree directory. Multi-line `/loop` prompts preserve
line breaks in dynamic and trailing-`every` modes, and `/loop --max-turns <N>`
with no prompt passes `maxTurns` to the autonomous loop. In plain `-p` mode
(which exits when the turn finishes), `CronCreate`, `ScheduleWakeup` (other
than `stop: true`), and `/loop` return an error instead of promising a timer
that cannot fire. `durable: true` (and `/loop --durable`, `--permanent`, `-p`)
and `maxCredits` (and `/loop --max-credits`) are omitted from tool schemas and
refused with an error.

`Monitor` watches a long-running shell command and sends stdout lines as
task-notification events (with batching, rate limiting, and a hard timeout cap
of 10 minutes in single-shot `-p` or 30 minutes in `stream-json`/SDK sessions).
WebSocket (`ws`) monitor sources are not supported.

`Bash` and `Monitor` share a single login-shell profile snapshot (`PATH`,
regular aliases, functions, and safe shell options from `~/.zshrc` or
`~/.bashrc`, captured once with a 5-second timeout and non-login fallback if
the profile fails or hangs). Stale zoder snapshots left behind by a killed
process are removed on a later start without touching snapshots of live
processes or files from qodercli. Permission checks for `Bash` and `Monitor`
evaluate both the raw command and its alias-expanded form (taking the stricter
decision for deny rules, path rules, sealed worktree directories, and dangerous
removals); explicit allow rules for a raw command name do not auto-allow a
command shadowed by a profile function or expanded by an alias to an uncovered
command, and the approval prompt states why (allow the expanded command, prefix
with `\` to bypass an alias, or use `command <name>` / a full path to bypass a
function). At most 64 background `Bash` and `Monitor`
commands may run at once: starting another fails until one is stopped with
`TaskStop`, and a foreground `Bash` command that hits its timeout is terminated
instead of moving to the background when all 64 slots are full. PTY mode is
not supported.

## Plan mode

With `--permission-mode plan` (or `general.defaultPermissionMode: "plan"`),
project files cannot be modified, and non-read-only commands, non-read-only MCP
tools, `Agent`, and `Workflow` are refused even when allow rules or
`--allowed-tools` name them. Only the session plan file below `~/.qoder/plans/`
may be written.
`--yolo` overrides `--permission-mode plan`. On `ExitPlanMode`, if the
approved `permissionMode` is unsupported or disabled, `zoder` reports the
warning in the tool result and on stderr and falls back without granting more
than was approved.

## Data directories

Sessions, task lists, plan files, saved rules and credentials for MCP servers
live in `~/.qoder` (`QODER_CONFIG_DIR` or `--config-dir` moves it), where
qodercli stores them as well:

- Either program lists and resumes the sessions of the other. `--continue` takes
  the latest one, whoever wrote it. Do not use one session in both at the same
  time: qodercli does not look at the lock that keeps two `zoder` processes
  apart.
- `--delete-session` also deletes sessions of qodercli. It refuses while a
  session is registered as open there, and for five minutes after a change to a
  session that `zoder` never opened.
- A session that used a model from a Qoder account continues with the model in
  settings, because Qoder account models are not available here.
- Rules that an SDK host saves go to `permissions` in `~/.qoder/settings.json`,
  or in `.qoder/settings.json` and `.qoder/settings.local.json` of the project.
  The rest of the file stays as it is, including comments. Rules targeting a
  file that the run does not read last only until the run ends (for example, in
  a project in the home directory, or with `--setting-sources`).

Earlier versions called `qodercli-zig` kept this data in `~/.qodercli-zig`. That
directory and the `QODERCLI_ZIG_*` variables are no longer used, and nothing is
migrated from there.

## Environment variables

| Variable | Effect |
|---|---|
| `QODER_CONFIG_DIR` | Overrides the `~/.qoder` configuration and state directory (same as `--config-dir`) |
| `QODER_BASH_DEFAULT_TIMEOUT_MS` | Overrides the default foreground Bash timeout in milliseconds (default `120000`, positive integer up to `2147483647`) |
| `QODER_BASH_MAX_TIMEOUT_MS` | Overrides the maximum foreground Bash timeout in milliseconds (default `600000`, at least the foreground default) |
| `QODER_BASH_DEFAULT_BACKGROUND_TIMEOUT_MS` | Overrides the default background Bash timeout in milliseconds (default `600000` in single-shot `-p`, `1800000` in `stream-json` and SDK sessions; bounded by the mode/foreground floor and background max) |
| `QODER_CLI_GLOB_TIMEOUT_SECONDS` | Overrides the search timeout in seconds for `Glob` and `Grep` (default `20`, positive integer) |
| `QODER_SHELL_PREFIX` / `CLAUDE_CODE_SHELL_PREFIX` | Wraps Bash commands, embedded skill shell commands, POSIX shell command hooks, and stdio MCP servers (`CLAUDE_CODE_SHELL_PREFIX` is used when `QODER_SHELL_PREFIX` is unset). Project `.qoder/.env` and `settings.json` `env` cannot set or override either variable |
| `QODER_FORCE_ENCRYPTED_FILE_STORAGE` | When set to `true` (qodercli's encrypted credential storage mode), `zoder` refuses to read or write MCP OAuth credentials |
| `QODER_AGENT_TEAMS` | Set to `1` to enable the `SendMessage` tool for subagents |
| `QODERCLI_PRINT_BG_WAIT_CEILING_MS` | Overrides the 10-minute idle wait limit in `-p` mode for background workflows, agents, and commands after the last turn (`0` waits indefinitely) |
| `QODER_FEATURE_WORKFLOWS_DISABLE` | Set to `1` or `true` to disable the `Workflow` tool |
| `MAX_STRUCTURED_OUTPUT_RETRIES` | Overrides the maximum number of failed `StructuredOutput` validation attempts per workflow `agent({ schema })` call (default `5`) |
| `QODER_ENABLE_AGENT_SESSIONS` | Set to `0` to keep every subagent in the foreground |
| `QODER_CLI_MAX_CONCURRENT_SUBAGENTS` | Maximum number of concurrent subagents (default `20`) |
| `QODER_CLI_MAX_SUBAGENT_SPAWN_DEPTH` | Allows subagents to spawn nested subagents when greater than `1` |
| `QODER_SIMPLE_SYSTEM_PROMPT` | Set to `1` or `true` to use shorter lean tool definitions for `Agent`, `Bash`, `Edit`, `Glob`, `Grep`, `Read`, `WebFetch`, and `Write`, plus the lean `Explore` agent description |
| `QODER_LEAN_BASH_GUIDANCE` | When `QODER_SIMPLE_SYSTEM_PROMPT` is enabled and the session starts in `--yolo`, set to `0` or `false` to keep the file-tool avoidance line in `Bash`'s description (default `true`, stripping it in `--yolo`) |

## PDF and image handling

Reading `.pdf` files uses Poppler (`pdfinfo`, plus `pdftoppm` for vision models
and `pdftotext` otherwise) when installed.

PNG images over 2000 px or 3.75 MiB (up to a 64 MiB source) are scaled with a
box filter and sent as baseline JPEG (within ~150 KB for MCP tool results).
JPEG, WebP, GIF, and interlaced or over-8000x8000 PNGs are sent unchanged within
3.75 MiB and refused above it, except oversized animated GIF, WebP or APNG files
whose first frame fits.

## MCP servers and OAuth

MCP servers are configured the same way as in qodercli, using `mcpServers` in
settings, `.mcp.json`, and `--mcp-config`.

Tools of MCP servers are listed by name only, and the model requests details for
the ones it needs. Setting `"mcp": {"lazyLoad": false}` declares all of them at
once. Tools marked app-only via `_meta.ui.visibility` are hidden from the model;
visibility and contract updates from `list_changed` or across reconnects and
session renewals take effect immediately for both lazy and eager calls,
including inside running subagents and later calls in the same reply.
Prompts from servers that declare the `prompts` capability run as
`/mcp__<server>__<prompt>` slash commands. `MCP_TIMEOUT` overrides the 30-second
MCP handshake, tool/prompt listing, and reconnection timeout.

A server that requires OAuth shows up as `needs-auth`. Sign in once from a
terminal:

```sh
zoder mcp login tracker     # opens the browser, or takes a pasted address
zoder mcp status
zoder mcp logout tracker
```

Tokens are stored in `~/.qoder/mcp-oauth-tokens.json`, readable only by you, and
refreshed when needed. Signing in or signing out applies to qodercli as well.
Credentials that qodercli encrypts (`QODER_FORCE_ENCRYPTED_FILE_STORAGE`) cannot
be used. In CI, set an `Authorization` header with `headers`, or provide a
configuration directory that is already signed in.

## Hooks

Hooks are configured under `hooks` in settings, matching qodercli.

Hooks run for these events: `SessionStart`, `SessionEnd`, `UserPromptSubmit`,
`PreToolUse`, `PostToolUse`, `PostToolUseFailure`, `PermissionRequest`,
`Notification`, `PreCompact`, `PostCompact`, `Stop`, `StopFailure`,
`SubagentStart`, `SubagentStop`, `TaskCreated`, `TaskCompleted`,
`WorktreeCreate`, `WorktreeRemove`, and `FileChanged` (fired by `Write`,
`Edit`, and `NotebookEdit`).

Each synchronous hook field is limited to 10,000 characters before merging:
larger outputs are saved to the session `tool-results/` directory with a 2 KB
`<persisted-output>` preview (except `PreCompact`, which accepts plain stdout
only and cuts overlong output in place). Parallel hook feedback is delivered in
completion order while permission decisions and input updates follow
configuration order. `SessionStart` hooks may return `initialUserMessage` to
start an initial turn; `Stop` and `SubagentStop` hooks may return
`additionalContext` to continue the turn. Async command hooks (and synchronous
command hooks that emit `{"async": true}` on their first stdout line) deliver
JSON `systemMessage` and `additionalContext` only, never plain stdout. With
`--include-hook-events`, `stream-json` adds `hook_event`, `display_reason`, and
tool `approval` metadata to the relevant frames.

A hook can be a command, an HTTP request, a prompt, or (in an SDK program) a
callback. Hooks of `type: "agent"` are not implemented yet: every unloadable
hook is reported on stderr with its event, layer or file, and reason, and while
hooks are enabled a matching synchronous `type: "agent"` hook fails closed on
blocking events instead of letting guarded calls through.

## Skills

Skills are loaded from `SKILL.md` files in `.qoder/skills`, matching qodercli.
Built-in skills include `agent-creator`, `skill-creator`, `hook-config`,
`workflow-authoring` (when workflows are enabled), and (in `--input-format
stream-json` and Agent SDK sessions) `loop`.

A skill with `context: fork` runs in an agent of its own, and only its answer
comes back. When you start it with `/name`, that answer is the result.

## Workflows

The `Workflow` tool runs plain JavaScript orchestration scripts in an embedded
QuickJS runtime (`agent()`, `parallel()`, `pipeline()`, `phase()`, `log()`,
`workflow()`, `args`, `budget`). Workflows always run in the background and
deliver a `<task-notification>` when they finish.

### Example workflow

Save a named workflow in `.qoder/workflows/audit.js` (project) or
`~/.qoder/workflows/audit.js` (user):

```js
export const meta = {
  name: "audit",
  description: "Inspect a directory and summarize findings",
  phases: [{ title: "Scan" }],
  inputSchema: {
    type: "object",
    required: ["target"],
    properties: {
      target: { type: "string", description: "Directory to inspect" },
    },
  },
};

phase("Scan");
const summary = await agent(`Inspect ${args.target} and list any issues.`, {
  label: "scan",
  phase: "Scan",
});
return { target: args.target, summary };
```

`export const meta = { ... }` must be the first statement and a pure literal
(no variables, calls, or template interpolation). Scripts are plain JavaScript,
not TypeScript.

### Where workflow files live and precedence

Named workflows are discovered from:

1. Project: `<project>/.qoder/workflows/` (`*.js`, or `<dir>/workflow.js` then `<dir>/index.js`)
2. User: `~/.qoder/workflows/` (`$QODER_CONFIG_DIR/workflows/` when overridden)

Dot-prefixed entries are ignored. Higher-priority sources win (project overrides
user, and `workflow.js` overrides `index.js` inside a directory); `--setting-sources`
controls whether `project` and `user` directories are read. In the skill/command
catalog, file-based skills (`SKILL.md` / `commands/`) take precedence over a
same-named workflow.

Invoke a named workflow in any of four ways:

- Slash command: `zoder -p '/audit {"target":"src"}' -m my/some-model --yolo`
- `Skill` tool: `Skill({ skill: "audit", args: "{\"target\":\"src\"}" })`
- `Workflow` tool: `Workflow({ name: "audit", args: { target: "src" } })`
- Inside another workflow script: `await workflow("audit", { target: "src" })`

When `meta.inputSchema` is declared, `Workflow` validates `args` before launch
(parsing a JSON-encoded object/array string automatically and defaulting omitted
args to `{}`). The built-in `workflow-authoring` skill provides the full script
reference on demand so the `Workflow` tool description stays short whenever that
skill is available. The built-in `deep-research` workflow requires `WebSearch`
and is withheld unless `WebSearch` is available to the session. `/workflows`
requires a terminal UI and is rejected in headless mode.

### Resuming

Every workflow run writes its script, `manifest.json`, `journal.jsonl`,
`output.json`, and `snapshot.json` under
`<project>/.qoder/sessions/<sessionId>/workflows/`. Completed `agent()` calls
are flushed to `journal.jsonl` immediately. To resume after stopping or editing
the script, call `Workflow({ scriptPath, resumeFromRunId })` (or
`Workflow({ resumeFromRunId })` to reuse the saved script and args): unchanged
`agent()` calls replay from the journal immediately, and new or edited calls run
live. `Date.now()`, argless `new Date()`, and `Math.random()` throw inside
scripts so journal keys stay deterministic.

### Ultracode

Pass `--reasoning-effort ultracode` or set `"ultracode": true` in settings to
enable standing ultracode reminders on models that support `xhigh` reasoning
effort (when `Workflow` is available and no explicit ordinary effort or stored
model effort overrides `settings.ultracode`).

### Limits and turning workflows off

- Script size: 512 KiB maximum; synchronous JS slice timeout: 2,000 ms
- Child `workflow()` nesting: 1 level deep (a child cannot call `workflow()`)
- Concurrency: `min(16, max(2, cpus - 2))` agents per workflow, 1,000 total
  agents per run, and 4,096 items per `parallel()`/`pipeline()` call
- Single-shot `-p` idle wait ceiling: 10 minutes by default
  (`QODERCLI_PRINT_BG_WAIT_CEILING_MS`, `0` waits indefinitely)
- Turn workflows off with `QODER_FEATURE_WORKFLOWS_DISABLE=1` (removes the
  `Workflow` tool, `workflow-authoring`, and named workflow commands), or hide
  only the tool with `--disallowed-tools Workflow` / `tools.exclude`.

## Instruction files and output styles

`zoder` reads the same instruction files and output styles as qodercli:

- `AGENTS.md` and `AGENTS.local.md` in the working directory, additional
  directories from `--add-dir` and `permissions.additionalDirectories`, and
  subdirectories loaded on demand when reading or `@`-mentioning files there
- Instruction rules in `~/.qoder/rules` and `.qoder/rules`
- Output style Markdown files in `~/.qoder/output-styles` and
  `.qoder/output-styles`, selected with `--output-style`, `outputStyle`, or
  `general.outputStyle`, plus the built-in `default`, `Explanatory` and
  `Learning` styles

## Subagents

The model can start `general-purpose`, `Explore` and `Plan`, as well as custom
agents defined in Markdown files in `~/.qoder/agents` and `.qoder/agents`:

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
`temperature`, `background` and `isolation` are supported, along with `skills`
(the agent starts with their text), `mcpServers` (names of existing servers, or
servers visible only to this agent) and `hooks` (`Stop` runs at the end of the
agent).

`--agents '{"name": {"description": "...", "prompt": "..."}}'` adds agent types
for one run, and an SDK program can define its own. `--agent name`, or `agent`
in settings, turns the main conversation into an agent of that type, using its
prompt, tools and model.

Agents run in the background unless the model asks for the result immediately,
and the model gets a turn when one finishes. An interrupt does not stop them;
`TaskStop` and `stop_task` do. An agent that leaves a command running continues
by itself when that command ends. With `QODER_AGENT_TEAMS=1`, a `SendMessage`
tool is available: it sends a message to an agent, which resumes where it left
off, including after `--resume`.

After the last turn, `zoder` waits up to ten minutes for background agents,
workflows, and commands, then stops them. `QODERCLI_PRINT_BG_WAIT_CEILING_MS`
changes that limit, and `0` waits indefinitely. For long-running workflows in
`-p` mode, set `QODERCLI_PRINT_BG_WAIT_CEILING_MS` higher (or `0`); every
completed workflow agent is flushed to `journal.jsonl` immediately so a stopped
run can still be resumed with `resumeFromRunId`. `QODER_ENABLE_AGENT_SESSIONS=0`
keeps every agent in the foreground.

At most 20 agents run at once (`QODER_CLI_MAX_CONCURRENT_SUBAGENTS`), and agents
cannot start other agents unless `QODER_CLI_MAX_SUBAGENT_SPAWN_DEPTH` is greater
than 1. Stream-json output includes agent calls and their results;
`--forward-subagent-text` adds what they say and think. Agent conversations are
saved next to the session transcript, in `subagents/`.

### Worktrees

#### Main session (`EnterWorktree` and `ExitWorktree`)

In a Git repository (or when `WorktreeCreate`/`WorktreeRemove` hooks are
configured), the model can call `EnterWorktree` to create a linked worktree in
`.qoder/worktrees/<name>` (on branch `worktree-<name>`, reusing a pre-existing
branch only when it points at the exact base commit and never deleting that
pre-existing branch later, or taking over an existing named worktree whose owner
session has ended) or attach to an existing registered linked worktree root via
`path` (subdirectories of a worktree are rejected; a nested repository under the
starting directory is allowed on first entry, while switching while already in a
worktree is limited to managed worktrees under `.qoder/worktrees`). Switching
updates the active working directory, workspace roots (replacing the original
directory while keeping `--add-dir` roots), hooks `cwd`, transcript
`cwd`/`gitBranch`, MCP roots (with `notifications/roots/list_changed`), and new
subagents. Deny rules and protected-path checks anchored to the original project
continue to apply inside the worktree, and `AGENTS.md`/`.qoder/rules` stay
resolved against the original project.

`ExitWorktree` restores the original working directory with `action: "keep"`
(releasing ownership and leaving the worktree and branch on disk) or
`action: "remove"` (deleting the checkout and only a branch created for the
worktree by this session when owned by this session; refuses if uncommitted
files, unpushed/detached commits, session-created or modified gitignored files
including `Write`/`Edit`/`NotebookEdit` targets, modified `.worktreeinclude`
copies, `Bash`-created ignored files other than disposable build/dependency
products such as `node_modules` or `build`, nested Git repositories with commits
or uncommitted files below ignored directories, or unverified state would be
lost unless `discard_changes: true`, listing any protected ignored paths; keeps
the session in the worktree on removal failure so it can be retried; and never
deletes a branch the session did not create).
Sessions that end while inside a worktree keep it on disk, deactivate live PID
ownership, and resume back into it with `--resume` or `--continue` (from either
the main checkout or inside the worktree, shared bidirectionally with
`qodercli`, including settling interrupted exits marked `pendingExit`). The
`--worktree` startup CLI flag is not supported yet and fails with a message.

#### Subagent worktrees

With `isolation: worktree`, in the agent definition or in the tool call, an
agent gets its own git worktree and branch in `.qoder/worktrees` of the main
checkout, matching qodercli. It starts from the default branch of `origin`, or
from `HEAD` when `"worktree": {"baseRef": "head"}` is set in settings.
Uncommitted changes are not included.

When the agent leaves no changes behind, the worktree and branch are removed.
Otherwise they stay, and the result names them: merge the branch, then run
`git worktree remove <path>`. A worktree with changes, or one that cannot be
checked, is never deleted, and qodercli's or your own worktrees are never
touched. Add `.qoder/worktrees/` to `.gitignore`; `zoder` does not do that for
you.

Worktrees protect against mistakes and are not a sandbox: `Write` and `Edit`
cannot leave the worktree for your checkout, but a command in `Bash` or an MCP
server can. MCP servers are shared with the session and run in the original
directory.

## Agent SDKs

An SDK starts one `zoder` process per session and talks to it over stdin and
stdout. Turns, interrupts, permission callbacks, hooks, skills, agents, MCP
servers with their sign-in (including servers inside the SDK program),
`resolve_model`, and session goals (`goalMaxTurns` in `initialize`, `set_goal`,
`set_goal_max_turns`, `get_goal`, `resume_goal`, `clear_goal`, and
`goal_updated`/`goal_cleared` system events) work.

Models come from `providers` in `~/.qoder/settings.json` or from
`resolve_model`. The Qoder account that the SDKs ask for is not used, so
`qodercli_auth()` is enough.

| SDK | Configuration |
|---|---|
| Python, up to v1.0.17 | `QoderAgentOptions(cli_path=".../zoder")` |
| Python, v1.0.18 and later | [`adapters/python`](../adapters/python/zoder_transport.py), a transport of a few lines |
| TypeScript | [`adapters/typescript`](../adapters/typescript/zoder-transport.ts), a transport |

Requests and options that are not supported fail immediately with a message.

Without an SDK, `--permission-prompt-tool stdio` opens the full control channel
for permission questions. Plain `--input-format stream-json` reads stdin
concurrently with running turns, advertises `interrupt_receipt_v1` and
`interrupt_cancel_queued_v1`, handles `interrupt` (with `cancel_queued`),
`set_model`, `set_permission_mode`, and `cancel_async_message` control requests
(returning `error_code: "unsupported_request"` for other subtypes), queues
mid-turn `user` messages with `priority` (`now`, `next`, `later`) and `uuid`,
and derives its exit code from the last `result` frame. Permission prompts
still require an SDK or `--permission-prompt-tool stdio`.
