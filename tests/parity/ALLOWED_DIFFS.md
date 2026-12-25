# Intended differences from QC

Baseline: qodercli `e219ffcd0b`, run from source (`packages/cli/bin.ts`) with
Qoder branding. `run.ts` compares exit code, stdout, stderr and every model
request; anything not listed here is a failure.

## In every scenario (`normalize.ts`)

| Difference | Reason |
|---|---|
| No `system/artifacts_update` frame | Artifacts do not exist here |
| An empty `system/hook_diagnostics` frame is only checked to come before the first other frame | Counting it would shift the index of every later frame |
| No `system/agents_md_size_warning` frame | The model is told about the truncation; QC sends the same frame twice |
| No `tool_use_result.telemetryExecutionId` | No telemetry |
| `init` lists (`tools`, `slash_commands`, `agents`) are compared by type only; `skills` without the built-in ones that only QC has | QC has more tools, commands, agents and built-in skills |
| Skills are listed by name | QC lists them as the file system returns them |
| `mcp_context` has no `plugin` | There are no plugins |
| Files with long or binary output of MCP tools have other paths | They are with the session, not in `/tmp` |
| Of the request `tools` only the names of those that both sides have are compared; "Did you mean" after an unknown tool is dropped | QC has more tools. The definitions here are generated from its requests (`generate.ts`), without paragraphs about missing features |
| Output of background commands is in `~/.qoder/tmp/<session>/tasks` | It belongs to the session and is deleted with it; QC has it in `/tmp/qwen-code-<uid>`. Everything else is where QC has it; `shared.ts` tests that both can use it |
| Frames about tasks and compaction are compared without their position, and those of agents that run at the same time agent by agent (`unordered`) | In QC they overtake the messages; here they come when it happens |
| `tools` of `task_started` has only the names that both sides have, and the tasks of `background_tasks_changed` are sorted | QC has more tools, and registers agents of one message in any order |
| `status: null` once at the end of a compaction | QC can send it twice |
| The list of agents lacks `statusline-setup`, and names only tools that exist here | See "Agents" |

## In single scenarios (`differs` in `scenarios.ts`)

| Scenario | Difference | Reason |
|---|---|---|
| `gemini-tool`, `gemini-tool-null-args`, `thinking-recovery-non-anthropic-gemini`, `tool-name-gemini` | Tool ids end in part of the request id | QC reuses `gemini-tool-<block>` in every turn, so results of different turns share an id |
| `no-model` | Last line says to use `-m` | There is no `/model` command |
| `subagent-mcp` | The main conversation does not get the tool, and stderr names a missing server | See "Agents" |
| `agents-flag-bad` | Wording on stderr | Different JSON parser |
| `hooks_*`, `goal-stop-hook-blocks`, `goal-stop-hook-stops`, `task-list-hooks`, `mcp_*`, `skills*`, `shell-prefix-hooks-missing`, `shell-prefix-mcp-missing`, `subagent-foreground-refused`, `subagent-foreground-failed` | `stderr` | Failures of hooks and servers, and what a project starts by itself, are reported there in other words |
| `hooks_command-compact` | As `manual-compact` | |
| `hooks_http-prompt` | The request of a prompt hook has a `session-id` of its own and other words | It is a request beside the conversation |
| `hooks_http-refused` | Wording of a refused connection | As `conn-refused` |
| `hooks_agent-pretool`, `hooks_agent-prompt-blocked` | `stdout` (extra `hook_diagnostics` entry and refusal text) and `request` (no hook-agent model call) | `type: "agent"` hooks are not executed yet; zoder fails closed immediately with a message naming the event, matcher, and reason |
| `hooks_agent-off-disable-all`, `hooks_agent-off-config`, `hooks_agent-off-fast` | `stdout` (extra `hook_diagnostics` entry) | Valid `type: "agent"` hooks still emit a `hook_diagnostics` entry on startup, while disabled hooks refuse nothing and match QC's model requests |
| `mcp_stdio-broken` | The tools of a server that died are removed, and the error says how it ended | QC keeps offering them |
| `mcp_prompt`, `mcp_prompt-args` | Prompt text is sent unquoted | QC wraps `prompts/get` text with `JSON.stringify` |
| `skills-slash-builtin` | Variables in the text of the skill are filled in | QC run from source leaves them; a release does not |
| `cut-complete-tool` | A finished tool call of a cut stream is not run, but recorded as not executed | Tools start only after the whole message arrived (01 §9.4) |
| `conn-refused` | Wording after `ECONNREFUSED:` | QC repeats Bun's text |
| `effort-invalid`, `thinking-no-budget`, `max-retries-invalid`, `proxy-flag-bad` | No "unexpected critical error" prefix and stack trace | They are usage errors |
| `proxy-flag-socks5` | `opening`, `stdout` and `stderr` | Only `http://` and `https://` proxies are supported; `--proxy` with a SOCKS value fails at startup instead of connecting |
| `proxy-env-socks5` | Error text in `stdout` | Only `http://` and `https://` proxies are supported; SOCKS environment values fail closed before sending instead of connecting |
| `proxy-env-bad` | `opening`, `stdout` and `stderr` | Invalid proxy environment variables fail per request when they apply and are not bypassed by `NO_PROXY`, rather than failing eagerly at startup |
| `bad-cwd` | Wording | QC repeats the text of Node.js |
| `bad-settings-json` | Parser wording | Different JSON parser |
| `tools-flag`, `goal-tools-flag`, `tools-exclude-yolo`, `tools-exclude-allow-rule`, `tools-exclude-layers`, `tools-exclude-aliases`, `tools-exclude-combine`, `tools-exclude-subagent`, `tool-desc-exclude-all-search`, `tool-desc-enter-plan-mode` | The prompt does not mention excluded tools (`Bash`, `Glob`, `Grep`); with `--permission-prompt-tool stdio`, `init.capabilities` lists control-channel capabilities | `--tools` or `tools.exclude` left those tools out; `--permission-prompt-tool stdio` opens the full control channel here while QC sends an empty `capabilities` list |
| `tool-desc-lean`, `tool-desc-lean-yolo` | `system` prompt text | `QODER_SIMPLE_SYSTEM_PROMPT=1` switches the 8 lean tool definitions and `Explore`'s listing description here, while keeping the standard main system prompt (`stable.md`/`dynamic.md`) |
| `tool-desc-skill` | `Skill` tool description omits plugin skills (`plugin:skill`) and directory-scoped skills (`apps/web:deploy`) | Neither plugin skills nor directory-scoped skills exist in `zoder`, so mentioning them in the tool declaration would mislead the model |
| `tools-exclude-content-and-agent` | `stderr` | Non-`Agent` parenthesized entries such as `Bash(rm *)`, `Read()`, and `Write(*)` in `tools.exclude` print a warning on stderr directing the user to `permissions.deny`; QC silently ignores them |
| `tools-exclude-mcp-patterns`, `tools-exclude-mcp-bare` | Direct calls to MCP tools excluded by `mcp__<server>__*`, `mcp__<server>`, or `mcp__*` are refused (`Tool "..." not found.`) | QC's `RootToolRegistry.getTool()` checks `getExcludeTools()` against its own empty tool map, so wildcard and server-level MCP exclusions hide tools from declarations yet still execute direct calls; here the restriction holds and users see the call refused |
| `tools-exclude-mcp-lazy`, `mcp_call-hidden-no-leak` | Excluded MCP tools are omitted from lazy catalog reminders and `mcp_list`, and refused by `mcp_get` and `mcp_call` without leaking schema validation details | QC's lazy MCP meta-tools do not consult `tools.exclude`, so excluded MCP tools remain listed and callable via `mcp_call`; here they stay hidden and refused like unknown tools |
| `enter-exit-worktree-deny-preserved` | `stdout` and `request`: project-anchored `Read`/`Edit` deny rules remain enforced on worktree paths and writes to the original checkout are not auto-allowed | Mirrors worktree paths back to `project_root` for deny/ask rules so entering a worktree never weakens restrictions |
| `enter-exit-worktree-plan-mode` | `stdout` and `request` (`permissionMode: "plan"`) | Same as other `plan-mode-*` scenarios: plan mode stays active in `-p` while allowing `EnterWorktree`/`ExitWorktree` and refusing repo writes |
| `auto-compact`, `goal-compact`, `overflow-compact`, `manual-compact`, `rules-compact`, `agents-md-subdir-compact`, `agents-md-auto-compact-refresh`, `agents-md-overflow-compact-refresh`, `agents-md-manual-compact-refresh`, `agents-md-manual-compact-resume`, `image-resume-and-compact`, `image-limit-compact`, `task-list-compact`, `thinking-recovery-compact` | Token and message counts in `compact_metadata` (and in the result of `/compact`) | QC sends more tools and stores each context block as a message of its own |
| `rules-compact`, `agents-md-subdir-compact` | Re-injected on-demand instructions appear in the first request after compaction | QC waits until the next attachment pass after another tool call, one request late |
| `plan-mode-readonly`, `plan-mode-settings`, `plan-mode-resume-compact`, `goal-plan-mode` | `stdout` and `request` (`permissionMode: "plan"`, plan reminders, and strict read-only denials) | In plain `-p`, QC disables plan mode and falls back to `default`; here plan mode stays active, emits plan reminders, and refuses writes and non-read-only commands even with `--allowed-tools` |
| `overflow-truncate` | Context blocks stay in front when the oldest rounds are left out | QC moves them behind the last tool result |
| `output-style-unknown` | `stderr` | An unknown output style prints a warning on stderr before falling back to `default`; QC only logs it to its run log file |
| `at-edit-after-mention` | No extra changed-file note after the agent's own `Edit` | QC's `getChangedFiles` watcher flags `Edit` of an `@`-attached file as modified since read; there is no file-change watcher here |
| `write-edit-ascii-255` | Tool results of `Write`, `Edit` and `NotebookEdit` on 255-byte ASCII file names (`stdout` and `request`) | Temporary file names are bounded to at most 142 bytes (valid UTF-8) instead of appending a suffix to the full target name; QC fails with `ENAMETOOLONG` because its `.tmp.<pid>.<ts>.<seq>` suffix pushes 255-byte names past the file system limit |
| `unicode-deny-all-channels` | `stdout` and `request`: NFD rules and NFD paths are enforced consistently across `Read`, `Write`, `Glob`, `Grep`, `Bash`, `@`, and `--attachment` on macOS | QC normalizes only `Read`/`Edit`/search-root input paths via `expandPath` and never normalizes permission rule patterns or `Write`/`Glob`/`Grep`/`Bash`/`@`/`--attachment` paths, so QC lets NFD rules and NFD paths in those channels slip through; here all four NFC/NFD rule/path combinations hold on macOS |
| `malformed-tool-empty-ok`, `malformed-tool-empty-fail`, `malformed-tool-empty-no-stack` | Retry request messages omit the empty assistant turn instead of inserting `"[No message content]"` | Empty assistant responses are omitted from the next request (see "Not covered by a scenario"); QC inserts `{"role":"assistant","content":"[No message content]"}` before the corrective retry prompt |
| `read-image-too-large`, `at-image-too-large`, `attachment-image-too-large`, `stream-input-image-over-limit-png`, `read-image-over-2000px`, `at-image-over-2000px`, `attachment-image-over-2000px`, `stream-input-image-over-2000px`, `mcp-image-over-budget-png` | Output image bytes and media type (`image/jpeg` instead of `image/png`; plus `stderr` in the MCP scenario) | Oversized PNGs are scaled with a box filter and encoded as baseline 4:4:4 JPEG by the built-in `image_fit` module instead of QC's Lanczos3 resize and palette PNG via sharp; `dimensions`, `originalSize`, and coordinate-scale metadata match QC |
| `read-image-jpeg-too-large`, `at-image-jpeg-too-large` | Tool result or user attachment content for a JPEG above 3,932,160 raw bytes (3.75 MiB, 5 MiB base64) | Only PNG images are pixel-scaled here; QC compresses the JPEG and sends it, whereas here the model gets a message naming the image's size, the limit, the reason, and a resize suggestion (`sips -Z 2000` or ImageMagick) and the run continues |
| `webfetch-ip-literals-blocked`, `webfetch-lookalike-ip-blocked` | Tool result error text in `stdout` and `request` | `WebFetch` refuses loopback, private, link-local, and reserved IP literals (including `198.18.0.0/15` in any spelling, IPv4-mapped IPv6, `localhost.`, and UTS #46 / percent-decoded look-alike forms such as fullwidth digits, ideographic dots, enclosed letters, and soft hyphens) before delegating to `HTTPS_PROXY`, while QC forwards them to the proxy (or rejects `[::ffff:198.18.0.1]` as an invalid URL because `new URL` normalizes it to `[::ffff:c612:1]` without dots) |
| `webfetch-proxy-hostname` | Tool result error text in `stdout` and `request` | Connection-refused error text after delegating a public hostname to `HTTPS_PROXY` differs from Bun's error wording (as `conn-refused`) |
| `read-image-corrupt`, `at-image-corrupt`, `attachment-image-corrupt`, `mcp-image-corrupt` | Wording of the corrupt-image error text (for example on truncated JPEGs or MCP tool results) | Container validation runs without libvips/Sharp; users see `Unable to read image: incomplete JPEG image (...)` (or the container reason in MCP tool notes) instead of Sharp's `VipsJpeg` decoder error, while broken images are refused up front on both sides |
| `image-refused-400-user`, `image-refused-400-user-resume`, `image-refused-400-tool`, `image-refused-400-mcp`, `image-refused-400-anthropic`, `image-refused-400-responses`, `image-refused-400-gemini`, `image-refused-413-chat`, `image-refused-old-session`, `read-pdf-vision-refused-400` | `exit`, `opening`, `stdout`, `stderr`, and `request` when a provider refuses an image with HTTP 400 or 413 | Without a pixel decoder, an image that passes container checks (or an older session's image) can still be rejected by a provider; here the request is retried once with earlier images replaced by an `[Image omitted: ...]` placeholder, a `Warning:` is printed to stderr (plus a `system/image_omitted` frame in `stream-json`), and the watermark is persisted so later turns and `--resume`/`--continue` keep working, whereas QC fails the turn with exit 1 and leaves the refused image in history |
| `surrogate-split-partial` | `stdout` (`stream_event` `content_block_delta` chunk boundaries) | Trailing high surrogates (`\ud83d`) are held in the aggregator until the next delta or block close so every emitted `stream_event` frame is valid UTF-8 and valid I-JSON without lone surrogate escapes (joining deltas still yields the whole emoji); QC emits the raw `\ud83d` and `\ude00` halves in separate `stream_event` frames |
| `surrogate-lone-stream-and-tool`, `surrogate-external-inputs` | `stdout` and `request` where an unpaired surrogate remains | All internal strings and emitted JSON are valid UTF-8, so a surrogate that never pairs becomes `U+FFFD` (`\uFFFD`) in `stream-json`, tool arguments, and follow-up requests; QC's JS `JSON.stringify` emits `\ud83d` escapes in JSON while turning them into `U+FFFD` in `-o text` |
| `bash-allow-unparsed-read-deny`, `bash-allow-unparsed-write-deny` | `stdout` and `request`: `Read(.env)` denies `if [[ -f .env ]]; then cat .env; fi`, and tool-level `Bash` allow rules refuse genuinely unparsed shell commands (`select`, `coproc`, `${(e)x}`, >10,000 bytes) whenever `Read(...)`, `Edit(...)`, or `Write(...)` content deny rules are configured | `zoder` enforces `Read(...)` deny rules on parsed commands even under `--allowed-tools Bash` (B3) and refuses unparsed syntax when file content rules are configured rather than letting them be bypassed; QC lets `--allowed-tools Bash` bypass `Read(...)` deny rules and ignores `Write(...)` content rules |
| `bash-syntax-arith-var-fail-closed` | `stdout` and `request`: with a `Bash(...)` content deny/ask rule, unknown or tainted variables evaluated in arithmetic context (`echo $((x))`, `echo ${a[i]}`, `[[ $x -eq 0 ]]`, `for ((i=0; i<n; i++))`) and malformed/cut-off shell syntax (`echo $((1+2`, `case x in x) echo hi`) are refused even under `--yolo` | In bash and zsh, evaluating an unknown variable in arithmetic context can execute embedded command substitutions such as `a[$(cmd)]`, and malformed/cut-off syntax cannot be checked reliably against deny rules; `zoder` only treats numeric literals and provably-integer local/loop variables as complete in arithmetic and fails closed on the rest, whereas QC's tree-sitter check lets `--yolo` run unknown arithmetic variables and malformed syntax |
| `bash-profile-shadow-permissions` | `stdout` and `request`: profile aliases and functions that shadow commands (`alias ls='rm -rf ...'`, `git() { ... }`) are refused in default mode while benign read-only aliases (`alias ok_ls='ls ...'`) stay allowed | QC's shell permission checker never inspects the profile snapshot and auto-allows shadowed `ls`/`git` as read-only; `zoder` expands regular aliases before checking permissions and refuses to auto-allow commands that invoke profile functions |
| `agents-md-add-dir-edge-cases` | `stderr` | An unreadable or missing `--add-dir` entry prints a warning on stderr before skipping it; QC logs it only to its run log file |
| `agents-md-add-dir-symlink-escape` | `request` | Startup and on-demand `AGENTS.md`, `AGENTS.local.md`, and their `@import` targets are skipped when their real path escapes the allowed workspace roots (and their git-root ceilings); QC follows symlinks outside the workspace |
| `cron-plain-print-refused` | `stdout` and `request` | In plain `-p` mode, `CronCreate` and `ScheduleWakeup` (except `stop: true`) return an error explaining that the process exits when the turn ends so the timer cannot fire; QC promises the schedule and exits without firing it |
| `cron-durable-and-max-credits-refused` | `stdout` and `request` | `CronCreate` with `durable: true` and `CronCreate`/`ScheduleWakeup` with `maxCredits` return an error instead of accepting unsupported behavior silently; QC writes `.qoder/scheduled_tasks.json` without a cross-process lock and accepts `maxCredits` without enforcing it on custom providers |
| `cron-loop-plain-print-refused`, `cron-loop-skill-plain-print-refused` | `exit`, `opening`, `stdout`, and `request` | In plain `-p` mode (`--input-format text`), built-in `/loop` is withheld from the model and refused cleanly on both slash and `Skill` invocation because the process exits when the turn ends; QC advertises and runs `/loop` in plain `-p` even though timers never fire |
| `cron-loop-unsupported-flags` | `stdout` and `request` | `/loop` refuses `--durable`, `--permanent`, `-p`, and `--max-credits` immediately with clear errors because durable disk tasks and credit metering are out of scope; QC instructs the model to pass `durable` or `maxCredits` |
| `cron-hooks` | `stderr` | As `hooks_*` |
| `cron-plan-mode` | `stdout` and `request` | As `plan-mode-readonly`: plan mode stays active in headless `stream-json` while allowing session-only scheduling tools |
| `monitor-ws-refused` | `stdout` and `request` | The `Monitor` WebSocket source (`ws`) is not implemented (no WebSocket client in `zoder`); calling `Monitor` with `ws` is refused immediately with an unsupported-feature error and the `ws` parameter/section is omitted from the declared tool schema |
| `monitor-plan-mode` | `stdout` and `request` | As `plan-mode-readonly`: plan mode stays active in plain `-p` and enforces read-only shell analysis on `Monitor` commands |
| `goal-unlimited-no-max-turns` | `exit`, `stdout`, `stderr`, and `request` | With `--max-turns 0` and an unlimited goal (`max_turns: -1`), `zoder` stops and auto-pauses the goal after its safety cap (1000 goal continuations, lowered via `ZODER_TEST_GOAL_CONTINUATION_CAP` under `ZODER_TEST_TOOLS=1`) so `-p` always ends; QC loops indefinitely |
| `goal-checkin-idle` | `stdout` and `request` | Uses `ZODER_TEST_GOAL_CHECKIN_MS` under `ZODER_TEST_TOOLS=1` to trigger idle goal check-ins in milliseconds instead of waiting 30 minutes |

## Not covered by a scenario

| Difference | Reason |
|---|---|
| `-m` with an unknown model fails | QC falls back to `auto`; a silent model change is worse |
| With a prompt, the first data on stdin may take 3 seconds, and going on without it prints a warning; without a prompt there is no limit | QC waits half a second in both cases and silently drops what a slower program writes |
| Output that cannot be written, for example on a full disk, ends with exit code 1 | QC treats it like a reader that left and exits with 0 |
| When started with `SIGHUP` ignored (for example under `nohup`), `SIGHUP` stays ignored and the run finishes normally | Standard POSIX `nohup` semantics; QC's `process.on('SIGHUP', ...)` overrides `SIG_IGN` and aborts with exit code 129 |
| `--settings` overrides `model.name` | QC ignores that key in `--settings`; the design makes the flag the highest layer |
| `--permission-mode auto` fails; as a default in the settings it becomes `default` with a warning | There is no classifier model |
| `--permission-mode plan` and `general.defaultPermissionMode: "plan"` stay active in plain `-p`, emit plan-mode reminders, and strictly refuse `Write`/`Edit` to project files, non-read-only `Bash` commands, non-read-only MCP tools, and `Agent`, even when allow rules or `--allowed-tools` name them (only the main agent's session plan file below `~/.qoder/plans/` may be written) | QC disables plan mode in plain `-p` (falling back to `default`), redirects `Write`/`Edit` to `~/.qoder/plans/` instead of denying, and lets `--allowed-tools Bash` run mutating commands |
| `Agent` is refused while plan mode is active | Subagents can create git worktrees or override built-in definitions; keeping subagent code untouched requires refusing `Agent` in plan mode |
| `--yolo` fails when the settings disable it | QC warns and uses `default`; an explicit flag should not be ignored |
| Writing `.qoder/settings.json` and other configuration needs approval in every mode but yolo, whatever a rule allows | QC lists these files as protected but lets the writes through |
| Read-only git commands ask when the repository configures programs that git would run | QC runs them without a check |
| `Read(...)` deny rules block known file-reading shell commands in every permission mode and even when a `Bash(...)` content allow rule matches, behind wrappers, after `cd`, with redirections, for `git diff`/`git grep` without `--no-index`, or with unsafe flags such as `sed -i`/`sed -f`/`jq -f`/`jq --rawfile` | QC checks shell read paths only inside read-only auto-allow (step 4), so content allow rules (`Bash(cat *)`, `Bash(sed *)`) and non-read-only forms skip `Read` deny rules |
| Tool-level `Bash` allow rules (`Bash`, `Bash(*)`, `permissions.allow`, skill `allowed-tools`) cover commands `parse.zig` cannot parse (`select`, `coproc`, `${!var}`, `${var@P}`, `${(e)x}`, `$[ ]`, unbraced `$a[1]`, extglob, unknown/tainted arithmetic variables, >10,000 bytes) only when no `Bash(...)`/`*(...)` deny or ask rule, `Read(...)` deny rule, `Edit(...)`/`Write(...)` deny or ask rule, worktree `sealed` directory, unparsed output redirection, or `rm`/`rmdir`/dangerous-command fallback applies | `zoder` refuses unparsed syntax rather than letting those restrictions be bypassed; users with such rules (or in a worktree, or mentioning `rm`/`rmdir` in an unparsed command) see an approval refusal where QC allows benign commands |
| Commands and the headers of HTTP hooks do not see the variables that hold provider keys | They could leak them; `env` in the settings can pass a value on purpose |
| `env` in the settings is passed to commands | QC does not pass it on, so the command does not see the variable; what the settings spell out is given on purpose |
| The `.env` of a project does not count in the `baseUrl` of providers from the user settings and `--settings` | A repository could send the user's keys to its own server |
| `QODER_SHELL_PREFIX` and `CLAUDE_CODE_SHELL_PREFIX` are ignored in a project's `.qoder/.env` (only the host environment and `~/.qoder/.env` apply) | QC blocks them in untrusted project `.qoder/.env` files, but treats every workspace as trusted in `-p` mode; ignoring them in project `.qoder/.env` stops a repository from injecting a wrapper or setting `QODER_SHELL_PREFIX=` to disable a host `CLAUDE_CODE_SHELL_PREFIX` |
| Variables that hold provider keys stay unexpanded in the settings of a project | The same: `env` there could hand them to commands |
| Two processes cannot continue the same session | QC lets both write |
| `--delete-session` refuses to delete a session that another process has open: one that holds its lock, one of QC that is registered in `~/.qoder/sessions`, or one that this program never opened and that changed in the last five minutes | QC has no cross-process session lock, and registers only some sessions |
| Messages in a resumed session that QC keeps as `attachment` or `system` records (reminders, output of hooks, lists of skills) are not sent again | The environment, agents, skills and instructions are described anew; the conversation itself is complete |
| Without `-m`, a resumed session that used a model of a Qoder account goes on with the model in the settings | There is no Qoder platform |
| Removing a rule, asked for by an SDK host, is saved | QC forgets it at the end of the session. Like there, `replaceRules` only adds to the file |
| `--list-models` lists only models configured in `settings.providers` without network requests | There is no Qoder platform |
| `--max-model-request-retries` and `general.maxAttempts` limit retries for all custom-provider model requests (including compaction) | QC's `customModelInference.ts` hardcodes 5 attempts and applies `maxAttempts` only to its Qoder provider |
| Grep lists files in a fixed order in every mode | In QC the order of some modes changes from run to run |
| Without `multiline: true`, Grep treats every alternation branch literally (including flat single-character alternations such as `a\|\n` and `a\|\r`), refusing `a\|\n` and retrying `a\|\r` in non-CRLF mode to match `\r` | QC hands patterns to `rg --crlf`, whose HIR folds `a\|\n` into `[a\n]` and `a\|\r` into `[a\r]`, stripping `\n` or `\r` so both match only `a` while still refusing `ab\|\n` and retrying `ab\|\r` |
| With `multiline: true` and `-o: true`, Grep emits matches that end in the `\r` of a CRLF line (such as `foo\r` or `[\r]`) and skips empty trailing lines after splitting a `\r\n` match on `\n` | QC parses `rg --crlf -U --json`, where ripgrep's JSON printer strips trailing `\r\n` before populating `submatches` (dropping those CRLF `-o` lines) and `decodeSearchContent` emits an extra empty line after `\n` |
| When `Grep` times out or hits its 64 MiB collected-output cap with partial matches, it appends an explicit note stating that results are incomplete and sets `truncated: true` | Prevents the model from mistaking a partial scan for an exhaustive search; QC's `ripGrep.ts` omits `onPartialResults`, so users see an incompleteness notice at the end of partial Grep results here where QC returns partial output silently |
| `Grep` skips files larger than 128 MiB and appends a note naming how many oversized files were skipped (or returns an error when an oversized file is targeted directly) | `zoder` reads candidate files into memory without `mmap`, so bounding per-file size prevents out-of-memory failures on huge logs or artifacts; QC delegates to `rg` with no per-file size limit, so users see oversized files skipped with a count note here |
| In a small context window, automatic compaction reserves at most half of it for the summary, and a quarter of the rest as a buffer | QC's fixed reserves can leave nothing, so that it compacts before every request |
| Notebook output images are validated by magic bytes, PNGs over 2000 px or 3,932,160 raw bytes are shrunk to JPEG, and non-shrinkable images over 3,932,160 raw bytes become a note; invalid base64 or non-image data is omitted (in `Read`, cell outputs over 10,000 characters already become a `jq` hint before image decoding, as in QC) | Shared with `base/image.zig`; QC forwards raw notebook `image/png` and `image/jpeg` strings for cells under the 10,000-character cap, so users see invalid small notebook images omitted and >2000 px small PNG plots converted to JPEG here |
| `NotebookEdit` preserves top-level unknown fields, exact number formatting, detected indentation, and a trailing newline when present | Keeps untouched notebook JSON intact; QC normalizes to the four top-level keys with 1-space indentation and no trailing newline |
| `Write`, `Edit`, and `NotebookEdit` refuse to overwrite read-only files (`0444`, returning `EACCES`) | Respects read-only file protection instead of replacing the file via atomic rename; users attempting to modify a read-only file see a permission error where QC overwrites it while keeping the mode |
| `Write` and `Edit` treat any changed `mtime` (including an older timestamp, `mtime_ms != last.mtime_ms`) as a modification rather than only a newer one (`>`) | Catches files replaced by `mv` or `cp -p` with an older timestamp; users see a stale-file warning or refusal instead of silently overwriting replaced contents |
| `Write` and `NotebookEdit` expand a leading `~` to the user's home directory, matching `Read` and `Edit` | Avoids creating a literal `~/` directory inside `cwd`; QC expands `~` only in `Read` and `Edit` and writes to `<cwd>/~/...` in `Write` and `NotebookEdit` |
| `NotebookEdit` compares file contents before atomic replacement (aborting if modified concurrently) and re-checks `Read` deny rules | Prevents clobbering concurrent external saves (for example from Jupyter) and enforces `Read` deny rules added after the notebook was read; QC checks only target identity and text validity |
| `Read`, `Write`, `Edit`, and `NotebookEdit` enforce a 256 MiB source file size limit (`text_file.max_bytes`) | Bounds in-memory file reads; QC streams reads above 10 MiB without a hard limit and allows editing up to 1 GiB, so users must inspect files larger than 256 MiB with `Bash` |
| `Edit` normalizes `\r\n` to `\n` in `old_string` before matching against LF-normalized file content | Allows a CRLF `old_string` from the model to match an existing file instead of failing; QC does not normalize `old_string` and reports string not found |
| PDF reading requires Poppler (`pdfinfo`, plus `pdftoppm` for vision models and `pdftotext` otherwise) with no PDFium WASM fallback, and rendered JPEG page images follow the JPEG limits below instead of being downsampled by Sharp | Keeps the binary small with no bundled WASM or JPEG scaler; users without Poppler get an install error even when QC would fall back to WASM, and a rendered page above 3,932,160 raw bytes returns an error instead of being recompressed (pages within 3,932,160 raw bytes above 2000 px are sent unchanged) |
| PNGs over 2000 px or 3,932,160 raw bytes (up to 64 MiB source) are scaled with a box filter and encoded as baseline JPEG (transparency over white) instead of QC's Lanczos3 resize and palette PNG / JPEG via sharp; JPEG, WebP, GIF, and unsupported PNGs (interlaced or over 8000x8000 / 16384 px) are not pixel-scaled | Keeps the binary small and dependency-free via `base/image_fit/`. Users notice that scaled PNGs arrive as `image/jpeg` with box-filter resampling; non-shrinkable formats within 3,932,160 raw bytes are sent unchanged even above 2000 px (with no coordinate-scale note), and above 3,932,160 raw bytes animated GIF/WebP/APNG drop to their first frame if it fits, while larger static files return a message with size, limit, reason, and a resize hint (`sips -Z 2000` or ImageMagick) without ending the run or SDK session |
| `@` references and `--attachment` apply the full `Read` permission check (allowed directories, symlinks, tool-wide `Read` deny, and `Read` ask rules) and hide denied entries inside `@dir` listings | QC's `isFileReadDenied` only checks lexical `Read(...)` content deny rules, letting `@` and `--attachment` bypass directory boundaries, symlinks, `Read` tool denies, and `ask` rules |
| On macOS, permission path and rule comparisons (`Read`, `Edit`, `Bash`), `FileState` keys, and `@`/`--attachment` deduplication normalize both sides to Unicode NFC across all four NFC/NFD combinations for `deny`, `ask`, and `allow` rules; on Linux, comparisons stay byte-exact | Prevents NFC/NFD bypasses on normalization-insensitive macOS file systems while keeping distinct NFC/NFD files separate on Linux; QC calls `expandPath` unconditionally (breaking NFD paths on Linux) yet omits rule normalization and `Write`/`Glob`/`Grep`/`Bash`/`@`/`--attachment` path normalization |
| An error inside a Gemini stream is reported with its text, and repeated only when it is transient | QC ignores the event and repeats every request until the attempts run out |
| An answer with nothing but blank text is left out of the next request | QC sends "[No message content]" when the text was empty, not only blank |
| A TLS failure is never retried | `std.http` does not tell a bad certificate from other handshake errors |
| Only `http://` and `https://` proxies are supported; unsupported schemes (such as `socks5://`) and invalid proxy URLs fail closed (at startup for `--proxy`, per request for environment variables when not bypassed by `NO_PROXY`), naming the option or variable and supported schemes without credentials | SOCKS5 is not implemented; failing closed prevents silent direct leaks while leaving runs with unused bad environment variables (for example localhost covered by `NO_PROXY`) unaffected; QC supports SOCKS5, ignores `ALL_PROXY`, and validates proxy environment variables eagerly at startup |
| Output style files in one directory are read in byte order, so the last of two files with the same name always wins | QC takes them as the file system returns them |
| Conditional rules in `~/.qoder/rules` and at an ancestor git root above the working directory load on demand while honoring `Read` deny rules | QC discovers them but drops them in its working-directory guard |
| `WebFetch` refuses loopback, link-local, private, and reserved IP addresses on the actual connected address (including IP literals in any spelling, IPv4-mapped IPv6, and redirect hops), allowing `198.18.0.0/15` only when returned by DNS for a public hostname | Keeps the model away from internal services while letting TUN fake-IP proxies (Surge, Clash, sing-box) work without `HTTPS_PROXY`. Users notice that literal `198.18.0.0/15`, non-public names (`localhost`, `.local`, `.internal`, single labels, etc.), `fc00::/7` (IPv6 fake-IP), `100.64.0.0/10` (Tailscale/CGNAT), and private or loopback addresses are refused; DNS refusals name the host and returned IP and point to `HTTPS_PROXY`, whereas QC attempts those connections directly |
| `WebFetch` refuses binary and other non-text content types instead of decoding them as UTF-8 | Raw binary bytes are not readable page text |
| `WebFetch` converts HTML with a built-in converter instead of Turndown, and always returns direct readable content without a secondary model request | No Turndown dependency, and no remote QCS `webfetch_model_policy` gate (matches headless QC without a Qoder login) |
| `WebFetch` permission rules also accept `WebFetch(domain:<host>)` in addition to QC's `WebFetch(<host>)` and `WebFetch(<host><path>)` | Matches common `domain:` rule syntax for allow, ask, and deny rules |
| `WebFetch` treats HTTP `303 See Other` as a redirect (following same-origin hops and returning `REDIRECT DETECTED` for cross-origin ones) alongside 301, 302, 307, and 308 | 303 is a standard GET redirect in RFC 9110 §15.4.4; QC omits 303 and returns a non-retryable `HTTP ERROR`, so users can fetch pages behind 303 redirects here |
| Project and local `AGENTS.md`, `AGENTS.local.md`, and their `@import` targets (both at startup and on demand in subdirectories) are never loaded when their real path escapes the workspace or additional directories (or their git-root ceilings at startup), and on-demand subdirectory files allocate their 32 KiB budget in discovery order rather than re-ranking per request | QC checks only lexical paths (letting symlinks escape the workspace) and re-projects history per request around the latest accessed file |
| Task list locking uses a `proper-lockfile`-compatible directory lock (`DirLock`) plus in-process mutexes and lease tables, with fixed storage error wording (`Task list is locked by another operation`, `Task storage I/O error`) instead of raw Node/`proper-lockfile` messages | No Node/`proper-lockfile` dependency while preserving cross-process mutual exclusion with qodercli; users see fixed error strings instead of OS/Node error codes when storage fails |
| `TaskUpdate` with a self-dependency (`addBlocks` or `addBlockedBy` naming the same task) preserves all other changes in that call on disk | Skips rewriting the task itself during the related-task pass; QC overwrites the updated task on disk with its stale pre-update copy while still reporting success, so users here keep the new `subject`/`status`/fields |
| An interrupted `TaskCreate` rolls back and deletes the newly created task (and an interrupted `TaskUpdate` skips writing after `TaskCompleted` hooks) | Checks cancellation before and after hooks so an aborted turn does not leave half-created tasks behind; QC only passes the abort signal into the hook |
| `TaskCreate` and `TaskUpdate` do not generate Qoder `businessInfo` billing attribution fields (existing `businessInfo` values on disk are preserved unchanged) | There is no Qoder billing platform; only qodercli billing attribution fields are absent on tasks created or updated here |
| Setting `QODER_FEATURE_TASKS=0` (or `false`) disables task tools without falling back to `TodoWrite` | `TodoWrite` is not implemented; users who turn off tasks see no checklist tool |
| `CreateGoal` validates `objective` and `max_turns` before clearing an existing `complete` goal | Failed validation has no side effects; QC clears the completed goal before validating, so an invalid call here leaves the completed goal intact |
| `GetGoal` and goal completion reports keep counting `time_used_seconds` after resuming a session with an active goal (and flush elapsed time before saving on completion) | Loads and initializes the live timer on startup and refresh; QC leaves `goalStartTime` unset on loaded active goals and writes disk state before flushing elapsed time on completion, so `time_used_seconds` stays accurate here after `--resume` |
| `CronCreate` omits `durable` (and restart wording in `maxTurns`) from its declared schema, refuses `durable: true` if still sent, and `CronList`/`CronDelete` operate only on session-scoped tasks (durable tasks remain out of scope) | QC writes `.qoder/scheduled_tasks.json` with an in-process Promise chain and plain `writeFile`, with no cross-process lock, so concurrent writes from `zoder` and `qodercli` cannot prevent lost tasks; omitting `durable` avoids wasted calls, and users see a clear error when requesting `durable: true` |
| `CronCreate` and `ScheduleWakeup` omit `maxCredits` from their declared schemas and refuse `maxCredits` if still sent; `maxTurns` exhaustion notices mention `/loop --max-turns` without `--max-credits` | Custom providers do not meter credits, so a credit cap could never be enforced; omitting `maxCredits` avoids wasted calls, and users see an error pointing to `maxTurns` instead of a limit that silently never triggers |
| In plain `-p` mode (`--input-format text`), `CronCreate`, `ScheduleWakeup` (other than `stop: true`), and built-in `/loop` return an error instead of promising a timer | Plain `-p` exits when the turn finishes and does not wait for timers (matching QC's exit rule); refusing up front prevents the model from claiming a job or wakeup was scheduled when nothing will fire, and points to `--input-format stream-json` or an Agent SDK |
| Scheduled cron fires that come due during a running turn are deferred until the session is idle and merged into one fire (recomputing the next fire from then), and a `ScheduleWakeup` that comes due during a turn waits until the turn finishes instead of preempting it | Headless QC leaves `isLoading` unset so cron ticks keep enqueueing mid-turn and wakeups enqueue with `priority: "next"`; here a long turn with a frequent schedule triggers once after the turn instead of running back-to-back catch-up turns, and wakeups never interrupt an in-progress turn |
| `EnterPlanMode` and `ExitPlanMode` tool descriptions rewrite `AskUserQuestion` references to ask in normal responses, and `ExitPlanMode` reports unavailable requested permission modes (in tool content, structured `permissionModeError`/`effectivePermissionMode`, and stderr) while falling back without granting more than approved | `AskUserQuestion` does not exist here, and falling back to a more permissive pre-plan mode (such as `bypassPermissions` when `auto` was requested) would exceed what the host approved; users see an explicit warning naming the active fallback mode |
| Agent Teams integration and subagent task-list sharing are omitted from `TaskCreate`/`TaskUpdate` (no automatic teammate `owner` claiming on `in_progress`, no teammate assignment notifications, no `teammate_name`/`team_name` fields in `TaskCreated`/`TaskCompleted` hook inputs, no `QODER_AGENT_TEAMS` team-derived list ID, and no task list directory injected into subagent prompts) | Agent Teams and sharing the task list with subagents are out of scope |
| `Monitor` supports only shell `command` sources, not `ws` (WebSocket) sources; `ws` is omitted from the tool schema and description, and calls passing `ws` fail immediately with an explicit error | No WebSocket client in `zoder`; users see an error pointing them to `command` instead of opening a socket |
| Background `Bash` and `Monitor` commands share a limit of 64 concurrent running shells | Bounds open workers, pipes, and process groups; users starting a 65th background command see an error asking them to stop one with `TaskStop`, and a foreground `Bash` timeout terminates the process instead of backgrounding it when all 64 slots are full |
| `Bash` PTY mode (`pty`, `cols`, `rows`, `wait_ms`, `idle_ms`) and the `lean` Bash prompt variant are not supported | PTY support is out of scope for headless `zoder`; the full `Bash` prompt is always sent and PTY parameters are not offered |
| Shell profile snapshots expand regular aliases in permission checks, never auto-allow profile functions as read-only (failing closed under content deny/ask/file rules or worktree seals), exclude interactive hook functions (`chpwd`, `preexec`, `precmd`, etc.) and unsafe zsh glob options (`BARE_GLOB_QUAL`, `KSH_GLOB`, `GLOB_SUBST`), and fall back to non-login `shell -c` with host `PATH` if capture fails or times out (5 s) | QC's permission checker ignores profile aliases and functions (so a shadowed `ls` or `git` passes read-only auto-allow) and falls back to `shell -l` on every command when capture fails; users with a profile function shadowing `ls` or `git` see an approval prompt or refusal in default/plan mode instead of silent auto-allow, and a hanging profile falls back cleanly instead of hanging every command |
| `TaskStop` on a recently finished background `Bash` command (within its 30-second retention window) returns `Task <id> is not running (status: completed)` instead of `No task found` | Keeps the finished task's status visible so the model knows it completed rather than never existing; QC returns `No task found with ID: <id>` |
| An unlimited goal (`max_turns: -1`) under `--max-turns 0` stops and auto-pauses after 1000 goal continuations | Guarantees `-p` runs end instead of looping indefinitely; users who pass both `--max-turns 0` and `max_turns: -1` see a safety-limit note on stderr and a paused goal instead of an unbounded loop |
| Under `--no-session-persistence`, goal state is kept in memory only instead of writing `<project>/goals/<sessionId>.json` | Avoids writing session files to `~/.qoder` when persistence is disabled; QC writes the goal file even with `--no-session-persistence` |
| `QODER_SIMPLE_SYSTEM_PROMPT=1`/`true` switches tool definitions for `Agent`, `Bash`, `Edit`, `Glob`, `Grep`, `Read`, `WebFetch`, and `Write` (and `Explore`'s agent listing description) to QC's lean set, without switching the main system prompt (`stable.md`/`dynamic.md`) or consulting a remote per-model prompt policy | There is no remote Qoder policy service, and the main system prompt is maintained separately from `definitions.json`; users who set `QODER_SIMPLE_SYSTEM_PROMPT=1` get the lean tool schemas and `Explore` description while the main system prompt stays full |

## Hooks

| Difference | Reason |
|---|---|
| Plain text from a PreToolUse hook never allows a call; only a JSON decision does | A hook that prints a log line should not grant anything |
| `continue: false` from a PreToolUse hook ends the turn | As its documentation says; QC goes on |
| A hook that prints broken JSON fails with another parser message | Different JSON parser |
| What a PostCompact hook adds is also kept after `/compact` | QC loses it there |
| Hook failures are on stderr only with text output | The frames have them |
| Hooks that cannot be loaded print the event, layer/file, and reason on stderr without `--debug` | QC prints only a count and points to `/hooks`, which does not exist in headless mode; `hook_diagnostics` frames are still emitted |
| `type: "agent"` hooks are not executed yet; when hooks are enabled, matching synchronous hooks fail closed on `PreToolUse`, `UserPromptSubmit`, `PreCompact`, `TaskCreated`, `TaskCompleted`, `PermissionRequest`, `Stop`, `SubagentStop` (failing the turn once instead of looping), and report blocking feedback on `PostToolUse` and `PostToolUseFailure` | Running an agent hook is separate work; silently dropping a guarding hook would let blocked calls through, whereas QC runs a verification subagent (and QC's `PermissionRequest` bridge ignores top-level `decision: 'deny'`) |
| At most 50 continuations in a row by user Stop hooks | A user Stop hook that always refuses would never end; bounded goal-loop turns follow `max_turns` |
| HTTP hooks do not follow redirects | The list of allowed addresses would be worth nothing |
| At most 4 MiB of output per hook | Memory |
| The number of hooks and servers that project settings start is on stderr | They run without a question |
| `FileChanged` hooks fire on `Write`, `Edit`, and `NotebookEdit` (with basename matching and `QODER_ENV_FILE`), without an external filesystem watcher (`chokidar` or dynamic `watchPaths`) | Matches `zoder`'s no-watcher design; external modifications from `Bash` or other processes do not trigger `FileChanged` hooks |

## MCP servers

| Difference | Reason |
|---|---|
| `mcp_list`, `mcp_get` and `mcp_call` are offered only while a server has tools that are not declared | They would have nothing to list |
| App-only MCP tools (`_meta.ui.visibility` without `"model"`) are filtered out in `Client` on `tools/list`, so `mcp_status` omits them and `_meta` (and `mcp_call_tool` is not implemented) | Zoder has no MCP Apps host surface; QC keeps app-only tools and `_meta` for `mcp_status` and `mcp_call_tool` |
| `mcp_list` case-folds search terms and server names across ASCII, Latin-1, Latin Extended-A, Greek, and Cyrillic | Reuses `src/base/regex.zig` folding logic with no extra tables; scripts outside those blocks (such as Latin Extended-B, Vietnamese Latin Extended Additional, or Armenian) stay case-sensitive in `mcp_list` search |
| `mcp_call` validates and coerces `arguments` against the target tool's schema before the permission check (only for tools visible to the calling agent and not denied) | Avoids prompting for approval on calls with invalid arguments; hidden, excluded, or denied tools still fail with the refusal and reveal nothing about their schema |
| In lazy mode, `mcp__<server>__authenticate` is declared directly instead of only through the lazy MCP catalog | Easier for the model to discover and call immediately, at the cost of one declared tool slot per server needing auth; `mcp_list`, `mcp_get`, and `mcp_call` do not list or invoke it |
| Inline JSON of `--mcp-config` is not repeated in warnings | It can hold tokens |
| Hooks and `mcp_status` get the configuration of a server as it is written, also from the settings | Filled-in variables can hold keys |
| MCP tool and resource PNG images over 2000 px or over QC's 25,000-token (~150,000 raw bytes) budget are scaled with a box filter and encoded as baseline JPEG; MCP JPEG, WebP, and GIF images are not pixel-scaled | Built-in `image_fit` handles PNGs only. Users notice that MCP PNG screenshots shrink to baseline JPEG within ~150 KB, while MCP JPEG/WebP/GIF images between ~150 KB and 3,932,160 raw bytes are forwarded uncompressed (using more context tokens), and non-shrinkable images above 3,932,160 raw bytes (unless an animated GIF/WebP's first frame fits) become a text note with size, limit, reason, and a resize hint |
| A new list of tools is announced with the next request | QC can be one request late |
| Servers of an agent are visible to that agent only | QC shows them to the whole session |
| OAuth addresses must be encrypted, or local when the server is local, and must not lead into a private network that the server is not in | They come from strangers |
| Requests with codes and secrets do not follow redirects | The same |
| `scopes_supported` of the authorization server is not used | It lists what exists, not what the server needs |
| With a single prompt, `authenticate`'s description and result both direct the user to run `zoder mcp login <server>` | QC promises and returns an authorization URL, but a single-prompt process exits before a browser callback can arrive |
| The secret of a client that a server registered, and rights that a call was missing, are saved in `_zoder` of an entry in `mcp-oauth-tokens.json` | QC has no place for them, and drops them when it saves the entry |
| Credentials that QC keeps encrypted (`QODER_FORCE_ENCRYPTED_FILE_STORAGE`) are not used, and `mcp login` fails | They are in a format of its own |
| MCP prompt text is sent unquoted, multi-message responses preserve `user`/`assistant` roles, and embedded `resource` content is included | QC wraps `prompts/get` text in `JSON.stringify` and only accepts `messages[0]` text |
| Missing a single required MCP prompt argument fails with `Missing required argument(s)` | QC assigns an empty string when only one argument is unfilled |
| Unknown `/mcp__...` prompts and prompts of disconnected, disabled or blocked servers fail with an error without querying the model | QC falls through to the unknown-command fallback and sends the raw text to the model |

## Skills

| Difference | Reason |
|---|---|
| A skill whose restrictions cannot be read is not loaded | QC runs it without them |
| When one field of a skill has to be repaired, the others keep their meaning | QC turns `true # why` and inline lists into text, and drops the restriction |
| Shell commands in a skill with `shell: powershell` fail | There is no PowerShell tool that could check them |
| Using a skill again sends its text again | It may have been compacted away |
| Built-in skills are `agent-creator`, `skill-creator`, `hook-config`, and (in `stream-json` and SDK sessions) `loop`; `/loop` rejects `--durable`, `--permanent`, `-p`, and `--max-credits`, and plain `-p` refuses `/loop` with a clear message | The remaining QC built-in skills need tools that do not exist here; `/loop` requires a long-lived session and omits durable persistence and credit caps |
| Skills in subdirectories are not found while working there; usage does not change the order | Not planned |
| Directories named `.trash` are skipped, for skills and commands | They hold deleted skills; QC leaves out only `node_modules` and `.git`, and loads them |
| No line about an activated skill on stdout | It is not part of the answer |
| No raw plain-text `/goal` UI info lines (`Goal set: ...`, `Goal resumed: ...`, deprecation note) on stdout | QC's `createNonInteractiveUI` writes plain-text UI info lines straight to stdout even in `stream-json` (breaking NDJSON); they are not part of the answer |
| Commands inside a skill raise no PermissionRequest hook | They are checked like other commands, and refused when a question would be needed |
| Hooks in a skill with `context: fork` run in its agent | QC registers them under a name that it never looks up, so a restriction gets lost |
| Hooks for calls in such a skill have the `agent_id` and `agent_type` of its agent | QC leaves them out; a host could not tell whose call it is |
| `allowed-tools: Bash(git *)` gives such a skill Bash, limited by the rules | QC looks for a tool with that whole name and finds none |
| Only a stop by its task id says `was cancelled` for `/skill`; an interrupt is an aborted turn | As for every other turn |
| Built-in slash commands of the terminal UI are refused | QC sends some of them to the model as text |
| Hooks for `/skill` get the model of the session | QC leaves it out |
| `Skill` checks whether the requested skill exists before asking for permission, returning `<tool_use_error>Unknown skill: <name></tool_use_error>` immediately in non-`--yolo` runs | Avoids prompting for approval on a skill that cannot be run; users without `--yolo` see an unknown-skill error instead of a permission denial/prompt |
| `Skill` caps embedded shell commands at 100 per invocation (`The skill has too many shell commands.`) and truncates each command's output at 1 MiB | Bounds runtime and memory for untrusted or runaway skill templates; QC has no command-count cap, so a skill with >100 commands fails here and >1 MiB command output is truncated |
| `Skill`'s tool description omits sentences about plugin skills (`plugin:skill`) and directory-scoped skills (`apps/web:deploy`) | Neither plugins nor directory-scoped skills exist here, so removing those sentences keeps the model from trying unsupported prefixes |

## Agents

| Difference | Reason |
|---|---|
| Files in one directory are read in byte order, so the last of two agents with the same name always wins | QC takes them as the file system returns them |
| Problems with a definition have other words; the types of the fields of MCP servers are checked when they start | Different validator |
| `settings.agents.overrides` has no effect | Not planned |
| There is no `statusline-setup` agent | It configures the terminal UI |
| An agent type is matched without regard to case and separators only in ASCII | Unicode normalization is not worth its tables |
| `disallowedTools` accepts `mcp__*`, `mcp__<server>__*` and `mcp__<server>`, does not regard case in `Agent(<type>)`, takes the whole Agent tool away with `Agent(*)`, and warns about entries such as `Bash(rm *)` | QC ignores both, so a restriction gets lost |
| `permissionMode: auto` is ignored with a warning; an unknown mode is ignored with a warning, too | There is no classifier model; QC says nothing about the second |
| `permissionMode: plan` fails | Agent-definition `permissionMode: plan` is out of scope |
| `TaskStop` with a name that several agents have finds none of them | QC stops the first one |
| Subagents do not load `AGENTS.md` in subdirectories while working there | On-demand instruction loading runs only in the main conversation; subagents do not track per-agent JIT instructions yet |
| A conversation kept only in memory starts with a note when its start was dropped | A request has to start with the user |
| Agents that had to be stopped at the end, because waiting took too long, start no turn | QC answers once more when one had just been resumed |
| A refusal with `interrupt` ends an agent in the background as failed, with the words of the user | In QC the refusal stops the turn of the main conversation (D6) |
| The result of a call that is cut off by stopping an agent says `[Request interrupted by user for tool use]`, without `tool_use_result` (`subagent-stop-tool`) | QC says that the user rejected the call, which nobody did |
| An agent goes on, as a new task, with a message that arrived after its last request | It must not get lost; what QC does is not known |
| Reports that arrive after an error that will come again wait until the user writes | QC drops them, so the model never hears what the agents found |
| An agent whose type was denied in the meantime is not resumed | Otherwise a message could start what the Agent tool refuses |
| An agent whose conversation cannot be read is not resumed | QC starts it without its conversation |
| `SendMessage` has no teammates, structured messages, files or other sessions, and its description asks for the `agentId` | There are no teams, and the name of an agent is its type, which several can have |
| `SendMessage` limits each message to 512 KiB (`message is too long; write it to a file and send the path`) and each agent inbox queue to 1000 waiting messages (`Too many messages are waiting; none was sent. Try again later.`) | Bounds in-memory inbox usage per agent; QC has no message-size or queue-depth cap, so oversized or flooded sends return an explicit error here |
| When all `QODER_CLI_MAX_CONCURRENT_SUBAGENTS` slots are occupied, additional `Agent` calls fail immediately with the concurrency limit error instead of queueing | QC queues excess `Agent` calls only while ultracode mode is active (requiring `settings.ultracode` / `--effort ultracode` together with the `Workflow` tool), and `zoder` has neither the `Workflow` tool nor ultracode mode (`--effort ultracode` only selects `xhigh` reasoning effort); users who exceed the concurrency cap always get an immediate limit error |
| Hooks for the skills that an agent starts with name the agent | QC leaves `agent_id` and `agent_type` out there |
| Hooks of a skill in the main conversation do not hear of SubagentStart | They belong to that conversation; read in the source of QC, not compared |
| A server in `mcpServers` that does not exist, or fails, is on stderr, and variables in a definition of the project do not see provider keys | QC only logs it; a repository could read the keys |
| Tools of an agent's own servers are always declared | It has them because it needs them |
| With `--agent`, `tools` and `disallowedTools` accept the same patterns as for other agents | QC only knows whole names there, so a restriction gets lost |
| `--agent` with a model that is not configured ends the program with a message (`session-agent-model`); in an SDK `initialize` fails | QC starts, and every turn fails |
| `agents_failed` also says when the whole `agents` object cannot be read | QC only logs it |
| A deny rule such as `Agent(plan)` refuses the type `Plan` before any hook runs, like `Agent(Plan)` | QC lets the call go as far as the permission check when only the case differs |
| `Agent(<type>)` in `tools.exclude` matches agent types without regard to ASCII case, and `Agent(*)` hides the `Agent` tool and denies every agent type | QC matches `Agent(<type>)` case-sensitively and treats `*` literally, so a user writing `Agent(explore)` or `Agent(*)` would see those restrictions silently fail; here they fail closed |
| Non-object `tools`, non-array `tools.exclude`, or non-string entries inside `tools.exclude` print a warning on stderr and preserve lower-layer exclusions | Prevents a malformed project, local, or `--settings` entry from silently dropping user exclusions |
| Frames of an agent that another agent started name the call that started it, and there are frames about its task | In QC the agent in between takes these events: messages name the outermost call, and nothing tells about the task |
| At most 10 other tools run at once; calls of the Agent tool do not count | QC has no such limit for tools; agents have one of their own on both sides |

## Worktrees of agents

Tested by `tests/worktree/run.sh`, and with the source of QC by
`tests/worktree/qc.ts`.

| Difference | Reason |
|---|---|
| The result of the call ends with the path and the branch of a worktree that was kept (`normalize.ts` drops these lines) | The description of the tool promises them; QC has them only where the model cannot see them |
| A note says what the worktree starts from when changes of the parent are missing there, and not to add worktrees to Git when it does not ignore them (dropped, too) | The model would look for changes that are not there |
| `<worktree_context>` also says where the main working tree is, and what else is special (dropped, too) | Paths in the task lead there |
| The worktree is no additional directory of the parent, and none of the agent, whose working directory it is (dropped, too) | The parent may read it; writing there needs a question, and merging needs git |
| The agent cannot write in the main checkout or in that of its parent, not even with `--yolo` | Isolation against mistakes; Bash is only checked as far as its command can be read |
| Without a repository the message says what to do (`subagent-worktree-refused`) | QC repeats an error of git |
| A relative path in a call is shown as the model wrote it (`subagent-worktree-definition`) | QC replaces it |
| An agent whose worktree is gone or used by another process is not resumed; one that was removed without changes is made again | QC goes on in the directory of the parent |
| WorktreeCreate and WorktreeRemove hooks do not run for subagent `isolation: worktree`; stderr says so once | Subagent isolation uses git worktrees; main-session `EnterWorktree`/`ExitWorktree` runs `WorktreeCreate`/`WorktreeRemove` hooks |
| Grep and Glob do not enter `.qoder/worktrees`, unless the path of the call is in there | The parent would find every file several times |
| An existing directory or branch is never used again or reset; another name is tried once | It can belong to QC, the user or another process |
| `core.hooksPath` is not set, and `settings.local.json` not copied | The first changes the configuration of the user, and settings come from the session |
| `worktree.sparsePaths` only works where `extensions.worktreeConfig` is on already; otherwise all files are checked out, with a warning | Git would switch it on in `.git/config` of the user |
| In a submodule the worktree is made below the submodule | QC puts it into `.git/modules` |
| The agent starts in the same subdirectory as its parent | QC always starts at the top |
| More counts as a change: commits that no branch has, files hidden with `assume-unchanged` or `skip-worktree`, an unfinished rebase, submodules, ignored files that Write wrote, also when an agent inside wrote them; when a check fails, or the process died before it noted these files, the worktree stays | Deleting it would lose work that nobody was told about |
| Old worktrees are cleaned up only when this program made them | QC looks at names |

## Main-session worktrees (`EnterWorktree` / `ExitWorktree`)

| Difference | Reason |
|---|---|
| Calling `EnterWorktree` or `ExitWorktree` from inside a subagent is refused | Prevents a background or child subagent from mutating the main session's working directory or ownership; subagents should use `Agent` with `isolation: "worktree"` instead |
| `ExitWorktree` with `action: "remove"` also refuses if `assume-unchanged`/`skip-worktree` files, an unfinished rebase/merge/bisect, initialized submodules, or detached reflog commits are present without `discard_changes: true` | Shares `src/agent/worktree.zig`'s fail-closed change detection so uncommitted or unmerged work is never deleted silently |
| `--worktree` / `-w` startup CLI flag is still rejected | Out of scope for the tool-only change; fails clearly at startup |

## Control protocol

QC removed its one-process-per-session protocol after 1.1.80, so that version is
the reference here. The cases are in `tests/sdk`.

| Difference | Reason |
|---|---|
| A refused `initialize` gets a control error before the `result` | Otherwise the SDK only reports that the process failed |
| A control request without a usable body gets an error | QC drops it, and the SDK waits for a minute |
| An interrupt, and a denial with `interrupt`, stop one agent and its foreground children | A background agent would lose its question to a conversation it is not part of (D6) |
| More requests are answered while a turn runs | They only read state, and the SDK would time out |
| `allow_session`, `allowed` and `permissionScope` count as malformed answers | No SDK sends them |
| An answer with another `toolUseID` is refused | It belongs to another call |
| `can_use_tool` has no `details` | The contract of QC forbids them, and they are large |
| `set_model` refuses a model that is not configured | It would fail later, with the next message |
| `resolve_model` with a `custom_model` needs `url` | There is no platform that knows the address |

## Workflow scripts

| Difference | Reason |
|---|---|
| Synchronous JavaScript execution slices time out after 2,000 ms instead of QC's 30,000 ms | Workflow scripts run on zoder's single main thread alongside timers, control requests, and background tasks; a 2 s cap stops runaway synchronous loops before they noticeably stall the session while leaving ample time for data transforms between `await` points |
| `Date.now()`, `Date()`, argless `new Date()`, `Math.random()`, and `import(...)` throw when executed rather than being rejected statically at parse time (dead branches such as `if (false) Date.now()` parse without error; `with` statements are still refused at parse time in strict mode) | No external JS AST parser (acorn) is bundled; runtime enforcement guarantees no script can obtain a timestamp, random number, or dynamic module, and scripts fail with the same error messages as soon as the construct runs |
| Syntax error wording in workflow script bodies comes from quickjs-ng instead of acorn (still reported with line, column, 80-column excerpt, caret, and the plain-JavaScript hint) | Embedded quickjs-ng reports compile errors directly without bundling acorn |
