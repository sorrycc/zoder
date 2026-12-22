# Intended differences from QC

Baseline: qodercli `7f1cfb85ad`, run from source (`packages/cli/bin.ts`) with
Qoder branding. `run.ts` compares exit code, stdout, stderr and every model
request; anything not listed here is a failure.

## In every scenario (`normalize.ts`)

| Difference | Reason |
|---|---|
| No `system/artifacts_update` frame | Artifacts do not exist here |
| No `system/hook_diagnostics` frame | Phase 4 |
| No `system/agents_md_size_warning` frame | The model is told about the truncation; QC sends the same frame twice |
| No `tool_use_result.telemetryExecutionId` | No telemetry |
| `init` lists (`tools`, `slash_commands`, `agents`, `skills`) are compared by type only | Their contents arrive in phases 2, 4 and 5 |
| Request `tools` are not compared; "Did you mean one of" is dropped | Phase 2 |
| No agent and skill list blocks in the first message | Phases 5 and 4 |
| The system prompt lacks the lines in `omitted-prompt-lines.txt` | They describe tools that are not registered yet |

## In single scenarios (`differs` in `scenarios.ts`)

| Scenario | Difference | Reason |
|---|---|---|
| `gemini-tool` | Tool ids end in part of the request id | QC reuses `gemini-tool-<block>` in every turn, so results of different turns share an id |
| `no-model` | Last line says to use `-m` | There is no `/model` command |
| `slash-unknown` | The note names no available commands | There are none |
| `cut-complete-tool` | A finished tool call of a cut stream is not run, but recorded as not executed | Tools start only after the whole message arrived (01 §9.4) |
| `conn-refused` | Wording after `ECONNREFUSED:` | QC repeats Bun's text |
| `effort-invalid`, `thinking-no-budget` | No "unexpected critical error" prefix and stack trace | They are usage errors |
| `bad-settings-json` | Parser wording | Different JSON parser |

## Not covered by a scenario

| Difference | Reason |
|---|---|
| `-m` with an unknown model fails | QC falls back to `auto`; a silent model change is worse |
| `--settings` overrides `model.name` | QC ignores that key in `--settings`; the design makes the flag the highest layer |
| `/compact` fails with "not supported yet" | Phase 2 |
| A TLS failure is never retried | `std.http` does not tell a bad certificate from other handshake errors |
