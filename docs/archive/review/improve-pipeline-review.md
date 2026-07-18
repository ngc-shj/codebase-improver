# Plan Review: improve-pipeline
Date: 2026-07-13
Review round: 1

## Changes from Previous Round
Initial review. Local LLM pre-screening (3 findings: timeout notation, non-interactive
gate execution, cross-platform date arithmetic) was applied before this round.

Finding IDs are prefixed per expert: FN- (Functionality), SEC- (Security), TEST- (Testing).

## Functionality Findings

- **FN-F1 [Critical]** Step 6 self-review uses agent-review scope `base:<resolved-base>`
  while candidate edits are still uncommitted (commit happens at step 7) — that scope
  diffs committed history only, so self-review sees an empty/stale diff and
  systematically approves without seeing content, defeating F8.
  Action: commit at end of step 4 before gates/self-review.
- **FN-F2 [Major]** Commit deferred to step 7 leaves steps 4-6 on an uncommitted tree;
  F9 rollback (checkout ORIG_BRANCH + branch -D) refuses or drags modifications onto
  ORIG_BRANCH, violating C8's porcelain-empty acceptance. Action: commit right after
  step 4; failure with uncommitted changes → WIP-commit on the work branch first.
- **FN-F3 [Major]** pr-create diffs against a literal `main` base with no BASE_REF
  seam; step 7 never threads the resolved base. On trunk/master/develop repos the PR
  body is silently wrong/empty. Action: decide and document in C8 — extend pr-create
  upstream or compose the PR internally.
- **FN-F4 [Major]** Step 7/C8 omit pushing the work branch before `gh pr create`;
  I2's permitted git set omits plain push. Happy path cannot succeed. Action: add
  plain upstream push as an explicit permitted step + I2 member.
- **FN-F5 [Major]** C3/C4 schema defines `task` only at the envelope, but the
  consumer walkthrough reads `candidates[].task` (merged shortlist needs it
  per-candidate). R40 shape mismatch. Action: add per-candidate `task`.
- **FN-F6 [Major]** C6's first forbidden-pattern entry (public-API signature change)
  mixes a prose procedure into a `pattern:` field — not executable; the core
  behavior-preservation gate would be guess-implemented. Action: rewrite as an
  explicit two-step exported-symbol-set comparison procedure.
- **FN-F7 [Minor]** C1 cross-references I5 for config/state single-owner; it is I4.
- **FN-F8 [Minor]** `_resolve_base()`/preconditions ignore detached HEAD (ORIG_BRANCH
  would be a SHA) and shallow clones. Action: `git symbolic-ref -q HEAD` precondition;
  shallow detection → clean abort.

## Security Findings

- **SEC-F1 [Major]** Slug derivation from untrusted candidate titles (e.g. TODO text)
  is unconstrained and feeds branch names/paths — a shell-metacharacter injection seam
  not covered by I1-I5. Action: allow-list slugification contract, "quoted args only"
  invariant, bats red fixture with metacharacter-bearing TODO titles.
- **SEC-F2 [Major]** PR-body composition of repo-sourced text (evidence, titles) has
  no output-side injection-guard derivation — crafted repo text could blend with
  tool-authored claims and manipulate the human reviewer. Action: fenced
  "repo text (untrusted):" rendering convention through a single quoting helper +
  new I-series derivation + inert-rendering fixture.
- **SEC-F3 [Minor]** Forbidden-pattern match target unstated (file-name list vs diff
  body). Action: pin all step-5 file-pattern greps to `git diff --name-only` output.
- **SEC-F4 [Minor]** Gate subprocess environment inheritance unbounded. Action: C2
  note — gate env = user env + CI=1; no secret-bearing variables ever exported.
- **SEC-F5 [Minor/Conditional]** Budget hard ceilings are prose without an
  enforcement locus (R42). Action: `config --json` clamps every budget before
  emission; consumers never re-clamp; over-ceiling bats test.

## Testing Findings

- **TEST-F1 [Major]** F9 rollback — the most safety-critical mechanical guarantee —
  has no automated test (classified prose; manual E2E once). RT7/RT8 violation.
  Action: extract rollback into a bats-testable hook; green-path + unclean-state
  red-fixture tests asserting restored state, not just exit status.
- **TEST-F2 [Major]** C2 `post` lacks committed cases for command-set drift and
  already-red-vs-newly-red classification; "red baseline never occurs" is untested
  prose (R42). Action: pin post's behavior on a red-entry baseline (distinct exit)
  and add drift + classification bats cases.
- **TEST-F3 [Minor]** Manual E2E has no per-step acceptance checklist. Action: fixed
  checklist table, reusable on later pipeline.md changes.
- **TEST-F4 [Minor]** VE4 stub-toolchain residual divergence risk (RT1) unstated
  unlike VE1-VE3. Action: acknowledge + add exit-2 and multiline/ANSI stub variants.
- **TEST-F5 [Minor, Adjacent→Security]** Scenario-7 TODO-injection guard has no named
  red fixture despite the blanket RT7 commitment. Action: injection fixture in
  make-target-repo.sh + prescreen assertion (no execution side effect; evidence is
  literal text).
- **TEST-F6 [Minor]** C7 mutation spot-check's "not-feasible" escape hatch unbounded.
  Action: require the specific infeasibility reason in the PR body (auditable).
- **TEST-F7 [Minor]** Ledger shipped/declined mutual exclusion unpinned. Action:
  define semantics (shipped is terminal; mark-declined on shipped id → exit 2;
  mark-shipped removes a declined entry) + bats case.

## Adjacent Findings

- **FN-F9 [Major, Adjacent→Security]** I2's derivation grep scans only this repo's
  `skills/ hooks/`; delegated skills (test-gen/agent-review/pr-create) are outside
  the invariant's scope. Action: document the delegated-skill trust boundary as an
  explicit assumption in the threat model (v1), or scan dependencies.
- TEST-F5 also tagged Adjacent→Security (covered above).

## Quality Warnings
None flagged by merge-findings.

## Recurring Issue Check

### Functionality expert
- R1-R11: n/a (no shared-utility duplication; reuses tri-tmpdir.sh, extract-ci-checks.sh, llm-commands.sh; no DB/UI/event constructs in scope)
- R12: pass — task-type enum {cleanup, coverage} handler coverage traced by I3
- R13-R17: n/a
- R18: pass — config closed-key-set (C1) is the single allowlist
- R19-R28: n/a
- R29: pass — external tool citations (eslint/ruff/prettier/gofmt/knip/ts-prune/vulture) accurate
- R30: n/a
- R31: pass — destructive ops are explicit forbidden patterns with reasons
- R32-R39: n/a
- R40: FINDING FN-F5 — per-candidate `task` field consumer/producer mismatch
- R41: pass — no declared-but-unbacked capability; self_review escalation flag config-backed
- R42: FINDING FN-F5, FN-F6 — I1-I4 well-formed; I5 adequate as bats-enforced
- R43: n/a
- R44: pass — I1 enforces unpiped gate status via _run_gate() chokepoint

### Security expert
- R1, R2: pass; R3: pass (output-side variant flagged as SEC-F2); R4-R17: n/a
- R18: pass (closed config key set, unknown keys dropped)
- R19, R20: n/a
- R21: pass — delegated sub-agents gated by post-hoc machine checks (C7 prod-untouched grep, C2 post green), not say-so
- R22-R28: n/a; R29: n/a; R30: n/a
- R31: pass — forbidden patterns enumerate force-push/merge/reset/stash; rollback is branch-delete only
- R32-R39: n/a; R40: n/a
- R41: pass
- R42: FINDING SEC-F1, SEC-F5 — slug sanitization and budget-ceiling clamp asserted without code-derived enforcement points
- R43: n/a
- R44: pass — I1 derivation grep + RT7 fixture
- RS1: n/a; RS2: n/a
- RS3: pass — closed key set validation, _validate_id chokepoint
- RS4: pass — N5 counts-only PR bodies avoid secret-bearing log leakage
- RS5: n/a; RS6: n/a (shell/rendering injection covered under R42/R3 as SEC-F1/F2)

### Testing expert
- R1-R41: n/a
- R42: FINDING TEST-F2 (post's baseline-red invariant is unenforced prose); I1-I5 otherwise carry grep/bats derivations
- R43: n/a
- R44: pass — I1 bats commitment: gate failing while piped must still be recorded red
- RT1: FINDING TEST-F4 — VE4 stub divergence risk unacknowledged
- RT2: pass
- RT3: n/a
- RT4: pass — SC7 defers concurrent-run locking; no race surface in v1
- RT5: pass — bats suites call the real hooks as subprocesses (sibling convention)
- RT6: n/a
- RT7: FINDING TEST-F1 (rollback: no automated red fixture), TEST-F5 (injection guard: no fixture)
- RT8: FINDING TEST-F1 (rollback must assert restored state)
- RT9: n/a

## Resolution Status (Round 1)
All 19 findings applied to the plan (none skipped — no Anti-Deferral entries
required). FN-F9 resolved by documenting the delegated-skill trust boundary
(threat-model item 5), which is the action the finding recommended.

---

# Plan Review: improve-pipeline
Date: 2026-07-13
Review round: 2 (incremental)

## Changes from Previous Round
All 19 Round-1 findings applied: commit moved to end of step 4; rollback extracted
to improve-rollback.sh; PR composition internalized (SC11 tracks pr-create seam);
plain push added to step 7/I2; per-candidate task field; two-step public-surface
procedure; detached/shallow preconditions; improve-render.sh (slug + fence) with
I6/I7; budget clamping; ledger exclusivity; post exit-2 on red baseline; E2E
checklist; VE4 residual risk; injection fixture.

## Functionality Findings (Round 2)
- **FN2-F1 [Major]** Self-review fix-loop mechanics unspecified (new commit vs
  amend; re-review after fix; iteration bound; coverage-candidate fix path).
- **FN2-F2 [Minor]** Multi-commit rollback interaction should be stated.
- **FN2-F3 [verified-closed]** Internal PR composition preserves user approval.
- **FN2-F4 [Minor]** F5 should enumerate self-review resolution as a push precondition.
- **FN2-F5 [Minor]** Infeasibility-reason authorship must be orchestrator-owned.

## Security Findings (Round 2)
All five Round-1 security fixes verified sound (slug fallback proven safe by the
hex-only id alphabet; internal PR composition's LLM egress uses pre-existing
loopback-probed plumbing).
- **SEC-R2-F1 [Minor]** Fence breakout via embedded backticks — delimiter must be
  max(3, longest run+1); breakout payload added to required fixtures.
- **SEC-R2-F2 [Minor]** WIP-commit lacked a sensitive-file guard (verify runs can
  create .env/keys; commits leave dangling objects) — scan-and-abort added.
- **SEC-R2-F3 [Minor, Adjacent]** Push remote hardcoded `origin` — now resolved
  from _resolve_base()'s remote, fallback origin.
- **SEC-R2-F4 [Minor]** Missing-`--orig` refusal case added (abort without deleting).

## Testing Findings (Round 2)
All seven Round-1 testing fixes verified adequate (rollback suite RT8-strong).
- **TEST2-F1 [Major]** Detached-HEAD/shallow preconditions had no fixture flags or
  bats coverage — resolved by extracting `improve-verify.sh preflight` + new
  fixture flags.
- **TEST2-F2 [Minor]** Precondition E2E-only risk — resolved by preflight
  extraction + explicit residual-risk note for pipeline prose ordering.
- **TEST2-F3 [Minor]** E2E checklist lacked the coverage/test-gen path — row 4b added.
- **TEST2-F4 [Minor]** _resolve_base() lacked a named bats assertion — added
  (trunk fixture, remote reporting).
- **TEST2-F5 [Minor]** Commit-timing E2E row marked load-bearing (regression guard
  for Round-1 Critical FN-F1).

## Adjacent Findings (Round 2)
- FN2-S1 [Minor→Security]: I7 derivation grep must cover the fix-loop's commit
  invocation — resolved by pinning fix commits to plain `git commit` (no amend).
- FN2-T1 [Minor→Testing]: fix-then-recheck E2E row — added as row 6b.

## Quality Warnings
None.

## Recurring Issue Check

### Functionality expert (Round 2)
- R1-R41: pass/n/a as Round 1; R40: pass (FN-F5 fix verified); R42: FINDING FN2-F1
  (fix-loop member-set unspecified — now resolved); R44: pass.

### Security expert (Round 2)
- R18, R31, R44: pass; R42: pass with fence-fixture gap (SEC-R2-F1 — resolved);
  RS3: pass (slug-fallback seam closed by hex alphabet); RS4: pass;
  RS6: FINDING SEC-R2-F1 (fence self-referential escape — resolved); others n/a.

### Testing expert (Round 2)
- R42: pass (soft spot TEST2-F4 — resolved); R44: pass; RT1: extended
  acknowledgement applied (TEST2-F2/F5); RT5: pass; RT7: FINDING TEST2-F1
  (resolved via preflight extraction); RT8: pass; others n/a.

## Resolution Status (Round 2)
All 15 findings applied (none skipped — no Anti-Deferral entries required).
Structural changes: fix-loop specification in step 6; `preflight` subcommand added
to C2; fence delimiter rule; rollback sensitive-file guard + missing-orig refusal;
resolved push remote; E2E rows 4b/6b + load-bearing note.

---

# Plan Review: improve-pipeline
Date: 2026-07-13
Review round: 3 (incremental)

## Changes from Previous Round
All 15 Round-2 findings applied (fix loop, preflight, fence delimiter, rollback
guards, resolved remote, E2E rows).

## Functionality Findings (Round 3)
- **FN3-F1 [Major]** The Round-2 push-remote fix was applied to F5 only — three
  restatements (pipeline step 7, C8 prose, I2 set) still hardcoded `origin`
  (R3 incomplete propagation). Fixed at all three sites; self-checked by grep.
- **FN3-F2 [Major]** C8's porcelain-empty acceptance had an unenumerated member:
  the sensitive-file-guard abort deliberately leaves the repo dirty on the work
  branch. Added as explicit exception (b); bats porcelain assertions scoped to
  non-sensitive-file fixtures.
- **FN3-F3 [Minor, Adjacent]** Named decline reason `diff budget exceeded after
  fix commit` added. Verified-sound notes: fix-loop × budget re-check interaction;
  preflight consumer chain; resolve vs _resolve_base distinctness.

## Security Findings (Round 3)
**No findings** (empty index; no escalation). All four Round-2 fixes verified
closed (fence delimiter correct by CommonMark construction; sensitive-file abort
prints paths never contents; prefix-string-in-payload inert by fence containment;
TOCTOU covered by SC7's accepted risk). One Adjacent recommendation applied
immediately: the step-4 success-path commit now runs the SAME sensitive-file scan
as the rollback path (symmetric guard).

## Testing Findings (Round 3)
- **TEST3-F1 [Major]** C10's rollback suite enumerated 3 of the 5 abort paths —
  missing-`--orig` refusal and sensitive-file-hit fixtures added to the suite
  list with RT8 state assertions.
- **TEST3-F2 [Minor]** Backtick-breakout payload now named explicitly in the
  render suite bullet.
- **TEST3-F3 [Minor]** `--no-resolvable-base` fixture flag + preflight red case
  (`failed:"base-unresolvable"`) added.
- **TEST3-F4 [note-only]** Row 6b inherits the blanket prose-ordering residual
  risk — covered by the existing acknowledgement; no action.

## Resolution Status (Round 3)
All findings applied (none skipped — no Anti-Deferral entries required).

---

# Plan Review: improve-pipeline
Date: 2026-07-13
Review round: 4 (convergence verification, all three perspectives)

## Changes from Previous Round
All 7 Round-3 findings applied; orchestrator self-checked FN3-F1's propagation by
grep before this round.

## Findings
**No findings** — all three expert hats returned clean:
- Functionality: FN3-F1 verified closed at all four restatement sites (derivation
  grep re-run; remaining `origin` tokens are plumbing constants or documented
  fallbacks); FN3-F2/F3 verified; consumer walkthroughs re-spot-checked
  field-complete for C1-C4; C5-C10 correctly carry no walkthrough (no external
  consumer shape). One stylistic scratch-note observed (not a defect) —
  cleaned up by the orchestrator.
- Security: SEC-R3 symmetric scan verified on both commit paths; fence/slug/
  refusal/remote fixes intact and undisturbed.
- Testing: all 5 rollback abort paths, breakout payload, and
  `--no-resolvable-base` case verified present; fixture flags, suite enumeration,
  and E2E checklist mutually consistent.

## Recurring Issue Check (Round 4, non-n/a rows)
R3 pass; R42 pass; R44 pass; RT7 pass; RT8 pass; RS6 pass. All other rows n/a,
unchanged from Rounds 1-3.

## Lock readiness
C1-C10 all assessed **ready**; Go/No-Go Gate flipped to `locked` (2026-07-13).

## Termination
Round 4 = all experts "No findings" → Phase 1 review loop closed at 4 rounds
(limit 10). Totals: 41 findings raised (1 Critical, 12 Major, 28 Minor/Adjacent),
41 applied, 0 skipped (no Anti-Deferral entries required).
