# Coding Deviation Log: improve-pipeline

Date: 2026-07-13. Entries record where Phase-2 implementation deviates from the
locked plan text, with reasons. Contract-conformant implementation decisions the
plan left open are also recorded here for reviewer visibility.

## D1 — Rollback "recorded at creation" realized as `--record` file (C8)

Plan text: rollback deletes "only the branch name recorded at step 3 in the run
tmpdir, never guessed by pattern" but did not specify the mechanism. Implemented
as an explicit `--record <file>` argument: the pipeline writes a two-line record
(`work=<branch>`, `created_from=<sha>`) at branch creation; improve-rollback.sh
refuses (exit 2, nothing changed) when the file is missing, unreadable, or its
`work=` line mismatches `--work`. pipeline.md updated by the orchestrator to
write the record at step 3 and pass `--base`/`--record` on the failure path.
Contract intent preserved; the flag makes the guard bats-testable.

## D2 — Slug input via stdin, not argument (C8/I6)

improve-render.sh `slug` reads the title on stdin. Reason: the title is untrusted
text; passing it as a shell argument would put it in command position at every
call site, exactly what I6 forbids. pipeline.md step 3 updated to the stdin form
with explicit candidate-id fallback.

## D3 — Fixture support paths live as siblings of the fixture repo (C10)

make-target-repo.sh places stub bins / marker dirs / bare "remote" / sentinel
files as sibling paths (`<dir>.stub-bin`, `<dir>.fixture-remote.git`, ...) rather
than inside `<dir>`. Reason: generator-owned files inside the work tree would
break the clean-porcelain precondition every green fixture must satisfy.
Documented in the fixture header ("sibling-path convention").

## D4 — `_run_gate` runs gate commands with inner `set -o pipefail` (C2/I1)

The R44 pipe-proof bats fixture caught that `bash -c "false | cat"` reports the
pipe tail's status, masking failure. Fixed by executing the resolved command as
`bash -c "set -o pipefail; <cmd>"` — pipefail scoped to the inner subshell only;
`_run_gate`'s own status read remains direct and unpiped (I1 intact). This is a
strengthening the plan's R44 wording implies but did not spell out.

## D5 — Prescreen `truncated` flag always present (C3/C4)

Plan: "capped at 50 with a truncated:true flag". Implemented as an always-present
boolean (`false` when not cut) — explicit-over-silent, consistent with the plan's
"no silent caps" rationale. bats pins both values.

## D6 — Dead-code detector: tool-backed path detects/skips only (C3)

knip/ts-prune/vulture presence yields configuration detection and skip reasons;
candidate production in v1 comes solely from the conservative zero-reference grep
heuristic (risk:"high"). Within the plan's "keep the heuristic simple and clearly
conservative" latitude; tool-backed candidate production is Phase-2-of-the-tool
material (SC3-adjacent).

## D7 — Sensitive-file guard abort uses exit 3 (C8)

Plan said "exit distinct code" without a number. Chosen: 3 (0 ok, 1 operational,
2 usage/refusal). Distinct from refusal exit 2 so callers can distinguish
"refused to act" from "acted-and-found-secrets, human disposal needed".

## D8 — improve-state.sh: not-a-git-repo → exit 1 (C1)

C1 did not enumerate the outside-a-repo case (preflight owns it in the pipeline).
Repo-keyed subcommands print a stderr diagnostic and exit 1 (operational) rather
than degrading silently. Consistent with the exit-code taxonomy.

## D9 — install.sh --help wording fix (C9)

Help text initially claimed --uninstall removes the state dir "if empty";
corrected to match actual behavior (state/config are user data, never removed).
Caught during the batch's own verification.

## Deferred parity gaps

None — no CI config exists (SC9); the repo gate is `bats tests/` directly.

## Manual E2E checklist execution (2026-07-13, pre-PR obligation)

Executed against fixture repos in the session scratchpad, using the repo-local
hooks (pre-install) with `IMPROVE_STATE`/`IMPROVE_CONFIG` env seams so no real
user state was touched. Results per plan checklist row:

| Row | Condition | Observed | Verdict |
|-----|-----------|----------|---------|
| 0 | dirty tree | `{ok:false,failed:"dirty-tree"}`, exit 1 | pass |
| 0 | detached HEAD | `{ok:false,failed:"detached-head"}`, exit 1 | pass |
| 0 | green | base=trunk, remote=origin resolved | pass |
| 1 | `--red-gate test` | baseline exit 1, report names test:1, no branch created | pass |
| 2 | ledger pre-seeded shipped id | id absent after subtraction | pass |
| 2 | over-budget presentation | prose row; budget fields (est_lines/files + clamped budgets) verified available | pass (data-level) |
| 4 | cleanup applied | scan-only exit 0 → commit exists before step 5 | pass |
| 4b | coverage gates | test-file-only diff → prod-untouched grep OK, post green (test-gen delegation itself = VE3 blocked-deferred) | pass |
| 5 | injected regression | post exit 1 naming test:1 → rollback → trunk restored, porcelain empty, work branch gone → mark-declined recorded | pass |
| 6 | agent-review present | `detect` → ollama/codex/claude; triage is prose | pass (availability) |
| 6b | fix-then-recheck | prose orchestration — covered by the blanket prose-ordering residual-risk note | recorded |
| 7 | no `gh` on PATH | absence detection demonstrated; pipeline stops before push per prose | pass |
| 8 | success bookkeeping | mark-shipped/mark-declined/mark-run; ledger shows shipped:1 declined:1 last_run stamped | pass |

Note (process): the first row-5 attempt read `post`'s exit status through a
`| head` pipe — an R44 violation in the E2E harness itself, caught and redone
unpiped. Recorded here as a reminder that R44 applies to verification harnesses,
not only product code.
