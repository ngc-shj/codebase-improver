# Code Review: improve-pipeline
Date: 2026-07-13
Review round: 1

## Changes from Previous Round
Initial review (Phase 3, on top of Phase 2's clean self-R-check baseline).
Ollama seeds timed out (large diff) — all experts ran full-diff review.
Pre-screen (local LLM): 3 findings — 1 fixed (dead-code grep fixed-string
exclusion), 2 rejected with evidence (_run_gate interpolation is the trusted-tier
contract; porcelain rename already handled).

## Functionality Findings
- **FN-F1 [Critical]** Skill prose invoked this tool's own hooks via bare relative
  paths (`bash hooks/improve-*.sh`), which cannot resolve when /improve runs with
  CWD = target repo — total functional break. Fixed: all sites qualified to
  `~/.claude/hooks/improve-*.sh` (sibling-skill convention); grep-verified zero
  unqualified remnants.
- **FN-F2 [Major]** generate-pr-title/body called with argv + raw diff, but
  llm-commands.sh reads stdin and expects composed shapes — the diff was silently
  discarded. Fixed: correct piped composition (classify-changes + summarize-diff
  for title; commit log + diff --stat for body).
- **FN-F3 [Major]** C6 public-surface check existed only as prose despite the
  contract requiring an implemented bats-tested function (R42). Fixed:
  `improve-prescreen.sh surface-check [--base][--allow]` + 6 bats cases
  (green/red/allow/moved/test-excluded/usage) + wired into tasks/cleanup.md.
- **FN-F4 [Minor, Adjacent]** --injection-todo SENTINEL line polluted the fixture's
  stdout contract. Fixed: moved to stderr.

## Security Findings
- **SEC-R3-CRIT-1 [Critical, escalate:true]** Sensitive-file guard bypass:
  git C-quotes porcelain paths containing backslash/quote bytes; unquoted-basename
  matching let `*.pem`/`*.key`/`credentials.json` under such paths pass silently
  (reproduced live). Fixed: `git status --porcelain -z` NUL parsing (paths arrive
  unquoted; rename records handled as separate fields); regression fixture proven
  red against the old parser on a scratch copy.
- **SEC-R3-MINOR-1 [Minor]** ` -> ` rename substring heuristic — subsumed by the
  -z rewrite (heuristic removed).
- Verified-sound: rollback refusal ordering; state atomic writes/trust gate;
  install.sh deletion scoping; fence delimiter math (incl. 200-run/CR/empty);
  slug locale safety (ASCII regex boundary + hex-id fallback); fixture path
  confinement; forbidden patterns absent from executable code; jq --arg only;
  I6/I7 hold; I1 unpiped; no egress; N5 counts-only.

## Testing Findings
- **T-F1 [Major]** Rollback rename branch untested (RT7). Fixed: staged-rename
  fixture (git mv to .env) trips the guard.
- **T-F3 [Major]** resolve tier 3 zero coverage + non-hermetic. Fixed:
  EXTRACT_CI_CHECKS env seam + stubbed tier-3 bats (used / empty-falls-through).
- **T-F2 [Minor]** colon-path parser risk. Fixed: defensive skip + header
  limitation note + bats case.
- **T-F4 [Minor]** Quarantine same-second clobber. Fixed: `.$$.${RANDOM}` suffix +
  two-corruptions bats case (proven red pre-fix on scratch).
- **T-F5 [Minor]** Coverage tier-2 error paths untested. Fixed: 2 bats cases
  (hook behavior was already correct).
- **T-F6 [Minor]** Shape test indexed [0]. Fixed: all(...) over 3-candidate array.

## Adjacent Findings
FN-F4 (fixture stdout, routed to testing scope — fixed). SEC scan asymmetry from
Phase 1 Round 3 already resolved via --scan-only wiring in pipeline.md Step 4.

## Quality Warnings
None (manual merge — Ollama merge-findings skipped; the three fenced json indexes
were joined mechanically; no cross-expert duplicates beyond the rename topic,
which SEC/TEST agreed on and the -z fix subsumed).

## Recurring Issue Check
### Functionality expert
R1-R41 pass/n/a (empirically verified preflight/resolve/baseline/post/rollback/
slug/fence/prescreen shapes against fixtures); R42 FINDING FN-F3 (fixed); R43 n/a;
R44 pass (pipe-proof bats + unpiped call sites confirmed).
### Security expert
R42 pass (I1/I2/I4 re-derived); R44 pass; RS1-RS6: new Critical filed under the
trust-boundary family (git-controlled quoting of guard input) — fixed; RS4 pass
(no real personal data; only fixture emails); others n/a/pass.
### Testing expert
RT7 FINDINGS T-F1/T-F3 (fixed); RT8 pass (state assertions throughout); RT5 pass
(real hooks as subprocesses); RT4 n/a; R42/R44 re-verified clean; isolation
verified (no real ~/.claude writes during suite; repo-local git config everywhere).

## Environment Verification Report
- VE1 (LLM soft dep): verified-local — pre-review.sh ran against a live backend;
  seed generation timed out and the documented fallback (full-diff review) was
  exercised; bats force-unavailability paths green (`bats tests/`).
- VE2 (gh pr create): blocked-deferred — links Phase 1 VE2 + deviation-log
  "Deferred parity gaps: none / VE2 justification in plan"; post-merge live run
  is the standing TODO.
- VE3 (Claude sub-agent behavior): blocked-deferred — links Phase 1 VE3; the
  delegation surfaces (test-gen prompt contract, agent-review CLI) are prose- and
  CLI-reviewed; post-hoc machine gates bats-tested.
- VE4 (real toolchains): verified-local within its acknowledged limits — stub
  variants (exit-2, noisy/ANSI, timeout) green: `bats tests/improve-verify.bats`.

## Resolution Status
### FN-F1 [Critical] bare relative hook paths — Fixed
- Action: qualified every own-hook invocation; grep-verified.
- Modified: skills/improve/{pipeline,SKILL}.md, tasks/{cleanup,coverage}.md
### SEC-R3-CRIT-1 [Critical] C-quoted-path guard bypass — Fixed
- Action: porcelain -z NUL parsing + red regression fixture; --scan-only added.
- Modified: hooks/improve-rollback.sh, tests/improve-rollback.bats
### FN-F2 [Major] — Fixed (stdin composition). Modified: skills/improve/pipeline.md
### FN-F3 [Major] — Fixed (surface-check + 6 tests). Modified: hooks/improve-prescreen.sh, tests/improve-prescreen.bats, skills/improve/tasks/cleanup.md
### T-F1/T-F3 [Major] — Fixed (fixtures + env seam). Modified: tests/improve-rollback.bats, hooks/improve-verify.sh, tests/improve-verify.bats
### Minors (SEC-R3-MINOR-1, T-F2, T-F4, T-F5, T-F6, FN-F4) — all Fixed (see review(1) commit)
All 12 findings fixed; none skipped — no Anti-Deferral entries required.
Suite: 119/119 green post-fix (commit 4467687).

---

# Code Review: improve-pipeline — Round 2
Date: 2026-07-13

## Changes from Previous Round
Verification of Round-1 fixes (commit 4467687). Found that the Round-1 `-z`
sensitive-file parse closed the C-quoting evasion but a downstream
`basename`+`case` classifier reintroduced two NEW bypasses (R43 — the narrow
instance was fixed, the broad property "a crafted filename evades the guard" was
not restored to safe).

## Findings (all fixed in commit "review(2)")
- **SEC-F1 [Critical, escalate:true]** basename bypass via leading-dash filenames
  (`-id_rsa.pem` → GNU basename parses as option → empty → passes). Live-repro'd.
  Fix: `basename --`.
- **SEC-F2 [Critical, escalate:true]** bypass via embedded-newline paths (unescaped
  under `-z`; case-glob anchored to whole basename → `safe\nid_rsa` passes).
  Live-repro'd. Fix: fail-closed on any raw newline in a porcelain record.
- **SEC-F3 [Major]** surface-check unquoted command-substitution word-split
  repo-controlled paths → a removed export in a space-path silently passed.
  Live-repro'd. Fix: array-quote the pathspec.
- **T-F1 [Major]** surface-check `--base`-omitted fallback branches untested. Fixed.
- **T-F2 [Minor]** cmd_scan_only outside-worktree guard untested. Fixed.

## Round-2 Functionality sub-review (LLM input shapes, late-arriving)
- **F1 [Major]** generate-pr-body composition injected a stray separator into a
  single-block input. Fixed (separator dropped).
- **F2 [Major]** classify-changes fed the full diff instead of `--name-only` path
  list. Fixed.
- **F3 [Minor]** cleanup.md exit-code contract omitted exit 2 / overloaded exit 1.
  Fixed (surface-check run-errors → exit 2, documented).

## Resolution Status (Round 2)
All findings fixed; none skipped. Suite 129→134 green. Because SEC-F1/F2/F3 touch
a security boundary and were within Round-1 fix scope, the tightening-only skip did
NOT apply — a Round 3 was mandatory.

---

# Code Review: improve-pipeline — Round 3
Date: 2026-07-14

## Changes from Previous Round
Round 3 was a class-wide adversarial sweep (R42 clause ①b — the classifier bypass
had now expanded 3×: C-quote → leading-dash → newline; a member-set that grows
repeatedly means the boundary was mis-derived, so enumerate the whole class).

## Findings (all fixed)
- **[Critical] trailing-character anchor evasion** — the `*.pem`/`credentials.json`
  `case` patterns are suffix/exact-anchored, so `server.pem ` (trailing space),
  `server.pem.` (trailing dot), `credentials.json ` all evaded the guard.
  Live-reproduced (exit 0 on shipped code). This was the 4th member of the same
  class. Interim fix: strip trailing whitespace+dots before matching (later
  superseded by the Round-3 redesign).
- **[Major] classify-changes / generate-pr-body input shapes** (from the Round-2
  functionality sub-review) — fixed.
- **[Minor] surface-check exit 2** for run-errors — fixed.

## Root-cause redesign (R42 convergence, user-approved)
Because the class had expanded 4×, patching the 4th instance was judged
insufficient. The classifier was rebuilt as a single `_normalize_basename`
chokepoint (basename --, embedded-newline fail-closed sentinel, lowercase, trailing
whitespace/dot strip) feeding structurally-distinct checks (exact allowlist, prefix
families, exact full-name, last-extension-segment set). `_has_embedded_newline`
folded into the chokepoint (no two-function drift). Double-extension resolves to the
final segment (`secret.pem.txt` → not sensitive), documented. 24 class-matrix tests.

## Resolution Status (Round 3)
All fixed. Suite 158/158 green.

---

# Code Review: improve-pipeline — Round 4 (convergence)
Date: 2026-07-14

## Changes from Previous Round
Convergence-decision round: adversarial break attempt on the redesigned classifier
+ R42 convergence-artifact decision.

## Part A — adversarial results
The classifier held against every input tried BEYOND the author's 53-case matrix:
tab-trailing (`server.pem\t`), bare `.pem` dotfile, mixed-case+trailing combos
(`Server.PEM. `), parent-directory/directory-name shadowing (correctly NOT flagged —
basename-only scope is intentional and documented), and rename OLD-path records in
BOTH directions. No input that should be sensitive returned exit 0. Class-closure
argument holds: every decision passes through the one `_normalize_basename`
chokepoint; no second raw-input entry into `_is_sensitive_path` exists.

## Part B — convergence recommendation: accept bats matrix + fail-closed design
A standing enumerating guard is NOT warranted. The redesign changed the failure
mode's shape (multiple raw-input paths → one normalization chokepoint), so the
"N members each needing control X" framing that justifies an enumerating guard does
not apply — there is one normalizer + one structurally-typed match set, not a
growing member-set. Fail-closed is real (newline/unparseable → sensitive sentinel;
no unknown→allow branch). No CI exists (SC9), the hooks ARE the product, and a
programmatic fuzz test would mostly duplicate the manual matrix. A future new
decoration vector is a normalization concern to add at the chokepoint + one bats
case, not a bypass of it.

## Findings
No findings (empty index). One out-of-scope observation (surface-check's
`git diff --name-only` failure returned exit 1 instead of 2 — the same F3 class)
was folded in by the orchestrator for consistency (now exit 2).

## Recurring Issue Check (Round 4)
R42: CLOSED (structural fix verified adversarially beyond author tests). R43: no
recurrence. R44: untouched subsystem, 158/158 green. RS3/RS6/RT7: the classifier
input-validation family is now closed by the normalization chokepoint.

## Termination
Round 4 = No findings across the adversarial pass → Phase 3 loop closed at 4 rounds
(limit 10). Because the R42 class expanded ≥2×, the convergence gate was assessed
explicitly (Part B) and satisfied by the root-cause redesign + fail-closed + the
class-matrix bats suite, in lieu of a CI guard the repo has no place to host (SC9).

Phase-3 totals: 21 findings across rounds 1-3 (4 Critical, 8 Major, 9 Minor), all
fixed; Round 4 clean. Final suite: 158/158 bats green.

## Environment Verification Report (final)
- VE1 (LLM soft dep): verified-local — degradation paths green; seed-timeout
  fallback exercised.
- VE2 (gh pr create): blocked-deferred — Phase 1 VE2; post-merge live run is the
  standing TODO; the manual E2E checklist (deviation log) walked steps 0-8 short of
  the real `gh` call.
- VE3 (Claude sub-agent behavior): blocked-deferred — Phase 1 VE3; delegation
  surfaces prose/CLI-reviewed, post-hoc gates bats-tested.
- VE4 (real toolchains): verified-local within acknowledged limits — stub variants
  (exit-2, noisy/ANSI, timeout) green.

---

# Code Review: improve-pipeline — Round 5 (user security review + verification)
Date: 2026-07-14

## Changes from Previous Round
An independent human security review (post-Round-4) found two live-reproduced
findings the triangulate Phase-3 rounds missed. Both were confirmed by the
orchestrator, fixed, and independently re-verified; the re-verification surfaced a
third adjacent finding, also fixed.

Root-cause note on the miss: the 4-round classifier work exhausted the "input
DECORATION" axis (how a filename is spelled) but never questioned two ORTHOGONAL
axes — the guard's INPUT SCOPE (working tree vs committed history) and rollback's
BRANCH PRECONDITION (is HEAD actually on the work branch). Different axis, different
class; the review lens has to vary the axis, not just enumerate members of one.

## Findings (all fixed)
- **USER-F1 [Critical]** rollback WIP-committed to the CHECKED-OUT branch, not
  necessarily the work branch. A repo verify command (arbitrary shell) can switch
  branches mid-run; a subsequent gate failure made rollback commit a WIP onto
  `main`/the base branch and delete only the work branch — violating "never edit the
  base branch" and "restore exactly". Live-repro'd (main mutated, work destroyed).
  Fix: `--record` mandatory; `git symbolic-ref --short HEAD` must == `--work`;
  `created_from` ancestor check; all before any mutation, each refusing with exit 2
  and no side effects. 4 new refusal bats cases (state-asserting).
- **USER-F2 [Major]** the sensitive-file scan read only the working tree, so a
  COMMITTED `.env`/key/`credentials.json` (from a self-review fix commit or a
  post-gate verify command) was invisible and could be pushed. Live-repro'd. Fix:
  `_scan_sensitive_committed <base>` over `git diff --name-status -z <base>...HEAD`
  reusing the one `_is_sensitive_path` classifier; `--scan-only --base` scans both;
  pipeline Step 7 gates push on it. 5 new bats cases.
- **SEC-R4-NEW-1 [Major, R44/R42]** (found during re-verification of USER-F2) the
  committed scan ran `git diff ... 2>/dev/null` without checking git's exit status,
  so an unresolvable `--base` (reachable via an unverified config `base_branch`
  override) yielded empty output → "clean" (fail-OPEN), silently disabling the
  push-time committed-secret gate. Live-repro'd (bad base → exit 0). This is the
  R42 sibling of surface-check, which fails CLOSED on the same shape. Fix: rev-parse
  --verify the base + check the diff exit status + fail closed (exit 2 run-error);
  NUL-safe parsing preserved via a temp file (command substitution cannot hold NUL);
  pipeline Step 7 treats exit 2 as "do not push". 1 new bats case.

## Prose/hook contract alignment
Verified: Step 4 work-branch invariant guard; Step 7 `--scan-only --base` with
exit-3/exit-2/exit-0 handling; Failure-path rollback passes all four now-required
args (`--record` mandatory); record-file format matches the hook's parser; no other
rollback invocation omits `--record`.

## Sibling-gap search (R42)
- HEAD-assumption before a mutation: only improve-rollback.sh chains mutating git
  ops; no sibling. improve-verify.sh uses symbolic-ref read-only. Closed.
- working-tree-vs-committed scan: surface-check already scans committed history;
  the Step-4 scan is intentionally working-tree-only (pre-commit) with Step 7
  covering the committed side. The one genuine sibling was the fail-open/fail-closed
  inconsistency (SEC-R4-NEW-1), now reconciled — both committed scanners fail closed.

## Recurring Issue Check (Round 5)
R31: n/a (no new destructive ops; reset/clean/stash still absent). R42: USER-F2's
committed scan REUSES the single classifier chokepoint (no new raw anchor); the
fail-open/closed sibling reconciled. R43: none. R44: SEC-R4-NEW-1 was a textbook
instance (masked exit status), now fixed to check status and fail closed. RS3:
n/a.

## Resolution Status (Round 5)
All 3 findings fixed; none skipped. Suite 158 → 168 green. USER-F1/F2 verified
sound by an independent adversarial re-review; SEC-R4-NEW-1 fixed and regression-
tested (bad-base → exit 2, valid-base → exit 3).

## Round 5 termination
All 3 findings fixed; final suite 168/168 bats green at that point.

---

# Code Review: improve-pipeline — Rounds 6-7 (user security review 2 + verification)
Date: 2026-07-14

## Round 6 — user review 2: push-time gate scoped wrong (both Critical, live-repro'd)
The Round-5 committed-secret scan was scoped wrong on two orthogonal axes — the
"input scope" understanding was doubly incomplete.
- **USER2-A [Critical]** the scan targeted the ambient `HEAD`, but `git push` sends
  `<work-branch>`. A post-gate verify command (Step 5) can move HEAD to the base
  branch; then `--scan-only --base trunk` diffs `trunk...HEAD` = empty while the
  work branch still carries a committed `.env` that push ships. Fix: `--scan-only`
  gains `--head <ref>`; the scan targets the explicit work branch; pipeline Step 7
  passes `--head <work-branch>` and adds a pre-push `HEAD==work` guard.
- **USER2-B [Critical]** the scan used THREE-dot `<base>...HEAD` (net tree diff), so
  a secret ADDED-then-DELETED within the work branch nets to nothing and is missed,
  though its blob ships in history. Fix: enumerate the TWO-dot range
  `<base>..<head>` per commit and flag INTRODUCTIONS (A/M/R-new/C-new); a deletion
  is never a hit, so a base-preexisting secret the work branch removes is correctly
  ignored while a within-range introduction is caught even if later deleted.
- Also corrected a bats test that had ENSHRINED the USER2-B unsafe behavior as a
  happy path — split into (i) base-preexisting-then-deleted → not flagged, (ii)
  within-range added-then-deleted → flagged (red-provable).

## Round 7 — verification: merge-commit gap (Critical, live-repro'd via push+clone)
Adversarial re-review of the range-scan confirmed USER2-A/B sound across 9/10 attack
cases but found a 10th:
- **SEC-R6-CRIT-1 [Critical, R44 class]** `git diff-tree` on a MERGE commit emits NO
  output by default (exits 0 silently). A secret introduced by the merge's own
  conflict-resolution tree — present in the merge result but in NEITHER parent, so
  reachable via no single-parent commit in the range — bypassed the per-commit scan
  entirely (verified by a real push+clone round trip: the secret was readable in the
  clone while the gate reported clean). Same R44 class as prior fail-open bugs: a git
  "success" that silently omits content, not a hard failure the exit-status check
  could catch. Fix: add `-m` (per-parent diff for merges — the merge-introduced path
  appears as `A` against every parent lacking it) and `--root` (parentless commits)
  to the diff-tree call. `-m` does not alter single-parent output; per-parent
  duplication is harmless (any hit → flag once). 2 new bats cases (merge-introduced
  → flagged, red-proven against the pre-`-m` code; clean merge → not flagged).
- Verified NOT gaps: rename-FROM a base-preexisting secret to an innocuous name →
  not flagged (by design — the work branch introduced nothing; a base-preexisting
  secret is out of scope for an introduction-only gate); surface-check's three-dot +
  ambient-HEAD is correct for ITS purpose (net API surface, and it runs at Step 5
  before the HEAD-drift window opens at Step 6) — not a sibling of this bug.

## Documented limitation (deferred)
The push-time scan is FILENAME-only: it flags secret-*shaped* paths, not a secret
embedded in an ordinarily-named file. Content scanning (gitleaks over
`<base>..<work-branch>`) is a recommended future enhancement, recorded in pipeline.md
Step 7 and not implemented in v1.

## Round 8 — user review 3: type-change (T) status excluded (Major, live-repro'd)
- **SEC-R7 [Major]** `--diff-filter=AMRC` excluded git's type-change status `T`. A
  base-preexisting sensitive NAME held as an innocuous symlink (`server.pem` →
  /dev/null), replaced by the work branch with a real file carrying key material,
  is reported as `T server.pem` — dropped by the filter, so the secret-shaped blob
  shipped (live-repro'd: `git show HEAD:server.pem` = key material, scan exit 0).
  `T` is an introduction of new content under a sensitive name, same category as
  A/M. Fix: `--diff-filter=AMRCT`; `T` routes through the same single-path-record
  branch as A/M (no parser change). 2 bats cases (sensitive T → flagged, red-proven
  against AMRC; innocuous T → not flagged). This is the same input-SCOPE-axis blind
  spot as USER2-B, one more git-status value deep — the introduction predicate must
  cover every way git reports "new content landed under this path" (A/M/R/C/T), not
  a subset.

## Final termination
Phase-3 grand total: 28 findings (7 Critical, 12 Major, 9 Minor) across 8 review
passes (3 triangulate + 1 convergence + 3 user-review + 1 verification), plus the
classifier root-cause redesign and the range-scan redesign. All fixed; final suite
180/180 bats green. Recurring lesson (memory): the sensitive-file guard was evaded
along THREE independent axes — input DECORATION (filename spelling, 4×), input SCOPE
(working-tree vs committed history; HEAD vs push target; net-diff vs history range;
A/M/R/C introductions but not T), and git-plumbing COMPLETENESS (diff-tree silent on
merges). Reviewing one axis exhaustively does not close the others; vary the axis,
enumerate the introduction predicate over EVERY git status value, and treat every
"git succeeded with empty output" as a potential R44 fail-open.
