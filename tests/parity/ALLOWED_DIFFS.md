# Intended differences from QC

Baseline: qodercli `dd73dc4ed7`, run from source (`packages/cli/bin.ts`) with
Qoder branding. `run.ts` compares exit code, stdout, stderr and every model
request; anything not listed here is a failure.

## In every scenario (`normalize.ts`)

| Difference | Reason |
|---|---|
| No `system/artifacts_update` frame | Artifacts do not exist here |
| No `system/hook_diagnostics` frame | Phase 4 |
| No `system/agents_md_size_warning` frame | The model is told about the truncation; QC sends the same frame twice |
| No `tool_use_result.telemetryExecutionId` | No telemetry |
| `init` lists (`tools`, `slash_commands`, `agents`, `skills`) are compared by type only | More tools, commands, agents and skills arrive in phases 4 and 5 |
| Request `tools` are not compared; "Did you mean" after an unknown tool is dropped | QC has more tools. The seven definitions here are generated from its requests (`generate.ts`), without paragraphs about missing features |
| Session files are in `~/.qodercli-zig`, output of background commands too | QC's directories are never written; its background output goes to `/tmp/qwen-code-<uid>` |
| No advice to use the Monitor tool when a long `sleep` is refused | There is no Monitor tool |
| Frames about tasks and compaction are compared without their position (`unordered`) | In QC they overtake the messages; here they come when it happens |
| `status: null` once at the end of a compaction | QC can send it twice |
| No agent and skill list blocks in the first message | Phases 5 and 4 |
| The system prompt lacks the lines in `omitted-prompt-lines.txt` | They describe tools that are not registered yet |

## In single scenarios (`differs` in `scenarios.ts`)

| Scenario | Difference | Reason |
|---|---|---|
| `gemini-tool`, `gemini-tool-null-args` | Tool ids end in part of the request id | QC reuses `gemini-tool-<block>` in every turn, so results of different turns share an id |
| `no-model` | Last line says to use `-m` | There is no `/model` command |
| `slash-unknown` | The note names no available commands | There are none |
| `cut-complete-tool` | A finished tool call of a cut stream is not run, but recorded as not executed | Tools start only after the whole message arrived (01 §9.4) |
| `conn-refused` | Wording after `ECONNREFUSED:` | QC repeats Bun's text |
| `effort-invalid`, `thinking-no-budget` | No "unexpected critical error" prefix and stack trace | They are usage errors |
| `bad-cwd` | Wording | QC repeats the text of Node.js |
| `bad-settings-json` | Parser wording | Different JSON parser |
| `tools-flag` | The prompt does not mention Bash | `--tools` left it out |
| `resume-unknown` | "Searched current project:" | Other worktrees of the repository are not searched |
| `auto-compact`, `overflow-compact`, `manual-compact` | Token and message counts in `compact_metadata` (and in the result of `/compact`) | QC sends more tools and stores each context block as a message of its own |
| `overflow-truncate` | Context blocks stay in front when the oldest rounds are left out | QC moves them behind the last tool result |

## Not covered by a scenario

| Difference | Reason |
|---|---|
| `-m` with an unknown model fails | QC falls back to `auto`; a silent model change is worse |
| With a prompt, the first data on stdin may take 3 seconds, and going on without it prints a warning; without a prompt there is no limit | QC waits half a second in both cases and silently drops what a slower program writes |
| Output that cannot be written, for example on a full disk, ends with exit code 1 | QC treats it like a reader that left and exits with 0 |
| `--settings` overrides `model.name` | QC ignores that key in `--settings`; the design makes the flag the highest layer |
| `--permission-mode auto` fails; as a default in the settings it becomes `default` with a warning | There is no classifier model |
| `--yolo` fails when the settings disable it | QC warns and uses `default`; an explicit flag should not be ignored |
| Writing `.qoder/settings.json` and other configuration always needs approval, also in yolo mode | QC lists these files as protected but lets the writes through |
| Read-only git commands ask when the repository configures programs that git would run | QC runs them without a check |
| Commands do not see the variables that hold provider keys | They could leak them; `env` in the settings can pass a value on purpose |
| The `.env` of a project does not count in the `baseUrl` of providers from the user settings and `--settings` | A repository could send the user's keys to its own server |
| Variables that hold provider keys stay unexpanded in the settings of a project | The same: `env` there could hand them to commands |
| Two processes cannot continue the same session | QC lets both write |
| Grep lists files in a fixed order in every mode | In QC the order of some modes changes from run to run |
| In a small context window, automatic compaction reserves at most half of it for the summary, and a quarter of the rest as a buffer | QC's fixed reserves can leave nothing, so that it compacts before every request |
| Images, PDF files and notebooks cannot be read | Out of scope |
| An error inside a Gemini stream is reported with its text, and repeated only when it is transient | QC ignores the event and repeats every request until the attempts run out |
| An answer with nothing but blank text is left out of the next request | QC sends "[No message content]" when the text was empty, not only blank |
| Thinking of sessions written before the provider was recorded is sent to every provider | Where it came from is not known; QC turns it into text |
| A TLS failure is never retried | `std.http` does not tell a bad certificate from other handshake errors |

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
| Only `--permission-prompt-tool stdio` or an SDK opens the protocol | Scripts that write user messages keep running line by line, as with QC today |
| Images in a message end that message with an error | Out of scope |
