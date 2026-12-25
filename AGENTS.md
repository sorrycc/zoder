# Working on zoder

zoder is a headless qodercli in Zig 0.17.1. qodercli ("QC") is the reference:
same output, requests, messages and exit codes, unless
`tests/parity/ALLOWED_DIFFS.md` gives a reason.

## Tests

- While working: `zig build test -Dtest-filter="<part of a test name>"`.
- Before the commit, once: `zig build test` and the related parity scenarios,
  `zig build && bun tests/parity/run.ts zig-out/bin/zoder <part of a name>...`
  (names are in `tests/parity/scenarios.ts`). Repeat only if the code changed
  since, by review fixes or a rebase.
- Do not run the full `zig build parity` unless the task asks for it.
- Read the whole output of a failed run before running it again.
- Tests run in parallel: no fixed ports or shared paths, use `testing.tmpDir`.
  Keep waits short, a second past the limit at most.

## qodercli

- Read QC sources in `~/.cache/zoder/qc-<first 12 digits of QC_COMMIT>/packages`.
  The tests make that copy themselves from `tests/parity/QC_COMMIT`.
- Never change that copy or `~/Projects/qodercli`, and do not clone QC again.
- Moving to a newer QC is a task of its own; see `docs/development.md`.

## Finding code

`docs/development.md` has the source layout and all commands. Most files start
with a `//!` comment that names the QC files they follow; list them with
`grep -m5 '^//!' src/<dir>/*.zig`. Some files are over 2000 lines: read the
part you need.

- `src/runtime/Turn.zig`: the loop of model and tools
- `src/runtime/contracts.zig`: interfaces between directories
- `src/tools/executor.zig`: how every tool call runs
- `src/tools/definitions.json`: generated, with `bun tests/parity/generate.ts tools`
