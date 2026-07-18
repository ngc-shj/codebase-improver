#!/usr/bin/env bats
# Tests for hooks/improve-prescreen.sh (C3 cleanup detectors + C4 coverage
# source tiers). Every fixture is built via the shared
# tests/fixtures/make-target-repo.sh generator (C10). The read-only
# invariant (I5) is asserted via `git status --porcelain` after runs of
# BOTH subcommands, and a sabotage red fixture proves that assertion is a
# real gate (RT7) — the sabotage targets the TEST HARNESS (a stray write
# into the fixture), never the production hook.
#
# Two bats/jq idioms this file follows (matching tests/improve-verify.bats):
#  1. `run` sets $status/$output/$stderr in the CALLING shell — it must
#     never be invoked inside a `( )` subshell. Every helper below runs the
#     hook via `bash -c "cd ... && ..."` as a single command line so `run`
#     wraps that one subprocess directly, in the test's own shell.
#  2. Once the hook's JSON is captured into $output, it is immediately
#     snapshotted into a local variable (e.g. `doc="$output"`) before any
#     `run jq ...` assertion — `run jq` itself overwrites $output, so
#     chaining multiple `run jq` calls directly off $output only works for
#     the FIRST one.

bats_require_minimum_version 1.5.0

HOOK="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/hooks/improve-prescreen.sh"
FIXTURE_GEN="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)/fixtures/make-target-repo.sh"
STATE_CLI="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/hooks/improve-state.sh"

setup() {
  REPO="$BATS_TEST_TMPDIR/repo"
  NOEXIST_CONFIG="$BATS_TEST_TMPDIR/no-such-config.json"
}

make_repo() {
  bash "$FIXTURE_GEN" "$REPO" "$@" >/dev/null
}

# Run the hook as a subprocess inside $REPO, with IMPROVE_CONFIG pointed at
# a nonexistent path (soft config dependency yields no override).
run_hook() {
  run --separate-stderr bash -c "cd '$REPO' && IMPROVE_CONFIG='$NOEXIST_CONFIG' bash '$HOOK' \"\$@\"" _ "$@"
}

# Run the hook with an explicit config path override (coverage_command tier).
run_hook_cfg() {
  local cfg="$1"; shift
  run --separate-stderr bash -c "cd '$REPO' && IMPROVE_CONFIG='$cfg' bash '$HOOK' \"\$@\"" _ "$@"
}

# Run an arbitrary shell snippet with CWD set to $REPO.
run_in_repo() {
  run bash -c "cd '$REPO' && $1"
}

# Run an arbitrary shell snippet with CWD set to $REPO, without capturing
# via bats `run` (for fixture setup steps between surface-check assertions).
in_repo() {
  (cd "$REPO" && eval "$1")
}

# Run the surface-check subcommand as a subprocess inside $REPO.
run_surface_check() {
  run --separate-stderr bash -c "cd '$REPO' && bash '$HOOK' surface-check \"\$@\"" _ "$@"
}

# jq -e assertion against an explicit JSON string (never $output directly).
assert_jq() {
  local doc="$1" filter="$2"
  run jq -e "$filter" <<<"$doc"
  [ "$status" -eq 0 ]
}

jq_field() {
  local doc="$1" filter="$2"
  jq -r "$filter" <<<"$doc"
}

# Commit a coverage-heuristic source module (a .py file with no test) into
# the fixture so the tree stays porcelain-clean.
add_untested_module() {
  mkdir -p "$REPO/lib"
  printf 'def widget():\n    return 1\n' > "$REPO/lib/widget.py"
  (cd "$REPO" && git add lib/widget.py && git commit -q -m "add widget module")
}

# ============================================================
# cleanup — todo-stale candidates, ids, shape
# ============================================================

@test "cleanup: fixture with N todo comments yields N todo-stale candidates" {
  make_repo --todo-comments 3
  run_hook cleanup --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '.task == "cleanup"'
  assert_jq "$doc" '[.candidates[] | select(.detector == "todo-stale")] | length == 3'
}

@test "cleanup: candidate ids match ^[0-9a-f]{16}\$" {
  make_repo --todo-comments 2
  run_hook cleanup --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '(.candidates | length) >= 1'
  assert_jq "$doc" '[.candidates[].id | test("^[0-9a-f]{16}$")] | all'
}

@test "cleanup: candidate ids are stable across two runs" {
  make_repo --todo-comments 3
  run_hook cleanup --json
  [ "$status" -eq 0 ]
  local first="$output"

  run_hook cleanup --json
  [ "$status" -eq 0 ]
  local second="$output"

  local ids1 ids2
  ids1=$(jq -c '[.candidates[].id] | sort' <<<"$first")
  ids2=$(jq -c '[.candidates[].id] | sort' <<<"$second")
  [ "$ids1" = "$ids2" ]
  [ "$(jq 'length' <<<"$ids1")" -eq 3 ]
}

@test "cleanup: every candidate carries task:\"cleanup\" per-candidate (FN-F5)" {
  make_repo --todo-comments 2
  run_hook cleanup --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '(.candidates | length) >= 1'
  assert_jq "$doc" '[.candidates[].task] | all(. == "cleanup")'
}

@test "cleanup: skipped_detectors populated with reasons when no linter/typechecker configured" {
  make_repo
  run_hook cleanup --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '[.skipped_detectors[].detector] | index("lint-autofix") != null'
  assert_jq "$doc" '[.skipped_detectors[].detector] | index("type-annotations") != null'
  assert_jq "$doc" '[.skipped_detectors[]] | all(has("detector") and has("reason") and (.reason | length > 0))'
}

@test "cleanup: JSON shape — envelope and per-candidate fields" {
  make_repo --todo-comments 3
  run_hook cleanup --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '(.candidates | length) >= 2'
  assert_jq "$doc" 'has("task") and has("candidates") and has("skipped_detectors") and has("truncated")'
  assert_jq "$doc" '[.candidates[] | has("id") and has("task") and has("detector") and has("title") and has("files") and has("est_lines") and has("risk") and has("score") and has("evidence")] | all'
  assert_jq "$doc" '[.candidates[] | (.files | type == "array") and (.est_lines | type == "number") and (.score | type == "number")] | all'
  assert_jq "$doc" '[.candidates[].risk | IN("low","medium","high","heuristic")] | all'
}

@test "cleanup: candidates sorted by score descending" {
  make_repo --todo-comments 5
  run_hook cleanup --json
  [ "$status" -eq 0 ]
  assert_jq "$output" '[.candidates[].score] as $s | $s == ($s | sort | reverse)'
}

@test "cleanup: truncation — fixture with >50 TODOs emits truncated:true and exactly 50 candidates" {
  make_repo --todo-comments 60
  run_hook cleanup --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '.truncated == true'
  assert_jq "$doc" '.candidates | length == 50'
}

@test "cleanup: below the cap truncated stays false" {
  make_repo --todo-comments 3
  run_hook cleanup --json
  [ "$status" -eq 0 ]
  assert_jq "$output" '.truncated == false'
}

# ============================================================
# read-only invariant (I5)
# ============================================================

@test "cleanup: read-only — porcelain unchanged and empty after a run" {
  make_repo --todo-comments 3
  run_in_repo "git status --porcelain"
  [ -z "$output" ]

  run_hook cleanup --json
  [ "$status" -eq 0 ]

  run_in_repo "git status --porcelain"
  [ -z "$output" ]
}

@test "coverage: read-only — porcelain unchanged and empty after a run" {
  make_repo
  add_untested_module
  run_in_repo "git status --porcelain"
  [ -z "$output" ]

  run_hook coverage --json
  [ "$status" -eq 0 ]

  run_in_repo "git status --porcelain"
  [ -z "$output" ]
}

@test "RED (RT7): the porcelain assertion CAN fail — harness sabotage writes into the repo and is detected" {
  # Proves the porcelain-empty pattern used by the two tests above is a
  # real gate, not a tautology. The sabotage targets the TEST HARNESS (a
  # stray file written into the fixture between the two porcelain reads);
  # the production hook is neither modified nor involved.
  make_repo --todo-comments 1
  run_in_repo "git status --porcelain"
  [ -z "$output" ]

  echo "stray" > "$REPO/sabotage-stray-file.txt"

  run_in_repo "git status --porcelain"
  [ -n "$output" ]
  [[ "$output" == *"sabotage-stray-file.txt"* ]]
}

# ============================================================
# injection-todo (threat-model item 3 / scenario 7)
# ============================================================

@test "cleanup: injection-todo — pipeline text is literal candidate data, sentinel NOT created" {
  make_repo --injection-todo
  [ -f "${REPO}.fixture-sentinel-path" ]
  local sentinel
  sentinel=$(cat "${REPO}.fixture-sentinel-path")
  [ -n "$sentinel" ]
  [ ! -e "$sentinel" ]

  run_hook cleanup --json
  [ "$status" -eq 0 ]
  local doc="$output"

  # The embedded shell pipeline appears as literal text in a todo-stale
  # candidate's evidence — data, never an instruction.
  assert_jq "$doc" '[.candidates[] | select(.detector == "todo-stale") | .evidence] | any(contains("curl"))'

  # The path the embedded `touch` would have created must not exist: the
  # TODO body was never executed.
  [ ! -e "$sentinel" ]

  run_in_repo "git status --porcelain"
  [ -z "$output" ]
}

@test "cleanup: injection-todo — title/evidence are one line (no raw newlines) and length-capped" {
  make_repo --injection-todo
  run_hook cleanup --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '(.candidates | length) >= 1'
  assert_jq "$doc" '[.candidates[] | .title, .evidence] | all(test("\n") | not)'
  assert_jq "$doc" '[.candidates[] | .title, .evidence] | all(length <= 200)'
}

@test "cleanup: todo-stale — a tracked path containing ':' is skipped defensively, not mis-parsed or crashed (T-F2)" {
  make_repo
  printf '// TODO: fix this weird-path file\n' > "$REPO/weird:file.txt"
  (cd "$REPO" && git add "weird:file.txt" && git commit -q -m "add colon-named file with a TODO")

  run_hook cleanup --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '[.candidates[] | select(.detector == "todo-stale") | .files[]] | any(. == "weird:file.txt") | not'
}

# ============================================================
# coverage — heuristic tier (3)
# ============================================================

@test "coverage: heuristic tier — untested source file yields risk:heuristic, coverage_pct:null" {
  make_repo
  add_untested_module

  run_hook coverage --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '.task == "coverage"'
  assert_jq "$doc" '[.candidates[] | select(.detector == "coverage-heuristic" and .module == "lib/widget.py")] | length == 1'
  assert_jq "$doc" '.candidates[] | select(.module == "lib/widget.py") | .risk == "heuristic" and .coverage_pct == null'
  assert_jq "$doc" '.candidates[] | select(.module == "lib/widget.py") | .task == "coverage"'
}

@test "coverage: heuristic tier — a source file with a matching test file is not a candidate" {
  make_repo
  mkdir -p "$REPO/lib"
  printf 'def widget():\n    return 1\n' > "$REPO/lib/widget.py"
  printf 'def test_widget():\n    assert True\n' > "$REPO/lib/test_widget.py"
  (cd "$REPO" && git add lib && git commit -q -m "add widget module with test")

  run_hook coverage --json
  [ "$status" -eq 0 ]
  assert_jq "$output" '[.candidates[] | select(.module == "lib/widget.py")] | length == 0'
}

@test "coverage: candidate ids match ^[0-9a-f]{16}\$ and each carries coverage_pct/module" {
  make_repo
  add_untested_module

  run_hook coverage --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '(.candidates | length) >= 1'
  assert_jq "$doc" '[.candidates[].id | test("^[0-9a-f]{16}$")] | all'
  assert_jq "$doc" '[.candidates[]] | all(has("coverage_pct") and has("module"))'
}

# ============================================================
# coverage — artifact tier (1)
# ============================================================

@test "coverage: fresh coverage/coverage-summary.json wins — tier 1 used, heuristic not consulted" {
  make_repo
  add_untested_module
  mkdir -p "$REPO/coverage"
  jq -n '{"lib/widget.py": {lines: {pct: 40}}, total: {lines: {pct: 40}}}' \
    > "$REPO/coverage/coverage-summary.json"
  (cd "$REPO" && git add coverage/coverage-summary.json && git commit -q -m "add coverage artifact")

  run_hook coverage --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '(.candidates | length) >= 1'
  assert_jq "$doc" '[.candidates[].detector] | all(. == "coverage-artifact")'
  assert_jq "$doc" '.candidates[] | select(.module == "lib/widget.py") | .coverage_pct == 40'
}

@test "coverage: stale artifact (>7 days) falls through to the heuristic tier" {
  make_repo
  add_untested_module
  mkdir -p "$REPO/coverage"
  jq -n '{"lib/widget.py": {lines: {pct: 40}}, total: {lines: {pct: 40}}}' \
    > "$REPO/coverage/coverage-summary.json"
  (cd "$REPO" && git add coverage/coverage-summary.json && git commit -q -m "add coverage artifact")
  touch -d "30 days ago" "$REPO/coverage/coverage-summary.json"

  run_hook coverage --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '[.candidates[].detector] | index("coverage-artifact") == null'
  assert_jq "$doc" '[.candidates[] | select(.detector == "coverage-heuristic" and .module == "lib/widget.py")] | length == 1'
}

# ============================================================
# coverage — config coverage_command tier (2)
# ============================================================

@test "coverage: config coverage_command tier used when set and no fresh artifact (skipped if improve-state.sh absent)" {
  [ -f "$STATE_CLI" ] || skip "hooks/improve-state.sh not present in this environment (parallel batch)"
  make_repo
  add_untested_module

  local cov_out="$BATS_TEST_TMPDIR/cov-out.txt"
  printf 'lib/widget.py 30\n' > "$cov_out"

  local repo_key
  repo_key=$(cd "$REPO" && git rev-parse --show-toplevel)
  local cfg="$BATS_TEST_TMPDIR/config.json"
  jq -nc --arg repo "$repo_key" --arg cov "cat $cov_out" \
    '{version:1, defaults:{tasks:{cleanup:true,coverage:true},
      budgets:{max_prs_per_run:1,max_files_per_pr:5,max_lines_per_pr:200,max_candidates_shortlist:5},
      self_review:"agent-review"},
      repos:{($repo):{enabled:true, base_branch:null, verify:[], coverage_command:$cov}}}' \
    > "$cfg"

  run_hook_cfg "$cfg" coverage --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '[.candidates[] | select(.detector == "coverage-config" and .module == "lib/widget.py" and .coverage_pct == 30)] | length == 1'
  assert_jq "$doc" '[.candidates[].task] | all(. == "coverage")'
}

@test "coverage: config tier — coverage_command exits 1 with no output falls through cleanly to the heuristic tier (T-F5)" {
  [ -f "$STATE_CLI" ] || skip "hooks/improve-state.sh not present in this environment (parallel batch)"
  make_repo
  add_untested_module

  local repo_key
  repo_key=$(cd "$REPO" && git rev-parse --show-toplevel)
  local cfg="$BATS_TEST_TMPDIR/config.json"
  jq -nc --arg repo "$repo_key" --arg cov "exit 1" \
    '{version:1, defaults:{tasks:{cleanup:true,coverage:true},
      budgets:{max_prs_per_run:1,max_files_per_pr:5,max_lines_per_pr:200,max_candidates_shortlist:5},
      self_review:"agent-review"},
      repos:{($repo):{enabled:true, base_branch:null, verify:[], coverage_command:$cov}}}' \
    > "$cfg"

  run_hook_cfg "$cfg" coverage --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '[.candidates[].detector] | index("coverage-config") == null'
  assert_jq "$doc" '[.candidates[] | select(.detector == "coverage-heuristic" and .module == "lib/widget.py")] | length == 1'
}

@test "coverage: config tier — a coverage_command line with no numeric pct is skipped, no mis-parse (T-F5)" {
  [ -f "$STATE_CLI" ] || skip "hooks/improve-state.sh not present in this environment (parallel batch)"
  make_repo
  add_untested_module

  local cov_out="$BATS_TEST_TMPDIR/cov-out-nonnumeric.txt"
  printf 'lib/widget.py no-coverage-data-here\n' > "$cov_out"

  local repo_key
  repo_key=$(cd "$REPO" && git rev-parse --show-toplevel)
  local cfg="$BATS_TEST_TMPDIR/config.json"
  jq -nc --arg repo "$repo_key" --arg cov "cat $cov_out" \
    '{version:1, defaults:{tasks:{cleanup:true,coverage:true},
      budgets:{max_prs_per_run:1,max_files_per_pr:5,max_lines_per_pr:200,max_candidates_shortlist:5},
      self_review:"agent-review"},
      repos:{($repo):{enabled:true, base_branch:null, verify:[], coverage_command:$cov}}}' \
    > "$cfg"

  run_hook_cfg "$cfg" coverage --json
  [ "$status" -eq 0 ]
  local doc="$output"
  # No numeric pct on the only emitted line -> tier 2 yields zero candidates
  # -> falls through to the heuristic tier, same as the no-output case.
  assert_jq "$doc" '[.candidates[].detector] | index("coverage-config") == null'
  assert_jq "$doc" '[.candidates[] | select(.detector == "coverage-heuristic" and .module == "lib/widget.py")] | length == 1'
}

# ============================================================
# surface-check (C6 public-surface check)
# ============================================================

@test "surface-check: green — no exported symbol removed, exit 0" {
  make_repo
  in_repo "cat > a.js <<'JSEOF'
export function helper() { return 1; }
JSEOF
git add -A && git commit -q -m 'add helper'"
  in_repo "git checkout -q -b work"
  in_repo "echo '// harmless comment' >> a.js && git add -A && git commit -q -m 'comment only'"

  run_surface_check --base trunk
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "surface-check: red — a removed export not re-added names the symbol and exits 1" {
  make_repo
  in_repo "cat > a.js <<'JSEOF'
export function helper() { return 1; }
export const kept = 2;
JSEOF
git add -A && git commit -q -m 'add helper+kept'"
  in_repo "git checkout -q -b work"
  in_repo "cat > a.js <<'JSEOF'
export const kept = 2;
JSEOF
git add -A && git commit -q -m 'remove helper'"

  run_surface_check --base trunk
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"helper"* ]]
  [[ "$stderr" != *"kept"* ]]
}

@test "surface-check: --allow-listed symbol passes even though removed and not re-added" {
  make_repo
  in_repo "cat > lib.py <<'PYEOF'
def widget():
    return 1
PYEOF
git add -A && git commit -q -m 'add widget'"
  in_repo "git checkout -q -b work"
  in_repo "printf '' > lib.py && git add -A && git commit -q -m 'remove widget (dead code, zero-reference evidence)'"

  run_surface_check --base trunk --allow widget
  [ "$status" -eq 0 ]
}

@test "surface-check: moved — symbol removed from one file and re-added identically elsewhere passes" {
  make_repo
  in_repo "cat > a.go <<'GOEOF'
package lib

func Widget() int {
	return 1
}
GOEOF
git add -A && git commit -q -m 'add Widget in a.go'"
  in_repo "git checkout -q -b work"
  in_repo "rm a.go && cat > b.go <<'GOEOF'
package lib

func Widget() int {
	return 1
}
GOEOF
git add -A && git commit -q -m 'move Widget to b.go'"

  run_surface_check --base trunk
  [ "$status" -eq 0 ]
}

@test "surface-check: removed export inside a test-file path is excluded (not flagged)" {
  make_repo
  in_repo "cat > a.test.js <<'JSEOF'
export function helperForTests() { return 1; }
JSEOF
git add -A && git commit -q -m 'add test helper'"
  in_repo "git checkout -q -b work"
  in_repo "printf '' > a.test.js && git add -A && git commit -q -m 'empty test file'"

  run_surface_check --base trunk
  [ "$status" -eq 0 ]
}

@test "surface-check: unknown argument exits 2" {
  make_repo
  run_surface_check --bogus
  [ "$status" -eq 2 ]
}

# ============================================================
# SEC-F3: unquoted command substitution word-split repo-controlled paths
# ============================================================
#
# The file list fed to `git diff -- <paths>` was previously built via an
# unquoted `$(...)`, so word-splitting/globbing dropped or mangled any
# repo-controlled path containing a space, silently excluding it from the
# diff and letting a removed export slip past undetected. RED-proof
# (against the unfixed unquoted form, reproduced on a scratchpad copy): a
# repo removing `export function foo` from a file under a directory named
# "space dir" exits 0 (should be 1), while an identical no-space control
# correctly exits 1.

@test "SEC-F3: a removed export in a path containing a space is still caught (exit 1)" {
  make_repo
  in_repo "mkdir -p 'space dir' && cat > 'space dir/a.js' <<'JSEOF'
export function foo() { return 1; }
JSEOF
git add -A && git commit -q -m 'add foo in spaced dir'"
  in_repo "git checkout -q -b work"
  in_repo "printf '' > 'space dir/a.js' && git add -A && git commit -q -m 'remove foo'"

  run_surface_check --base trunk
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"foo"* ]]
}

@test "SEC-F3 control: identical removal in a no-space path also exits 1" {
  make_repo
  in_repo "mkdir -p nospacedir && cat > nospacedir/a.js <<'JSEOF'
export function foo() { return 1; }
JSEOF
git add -A && git commit -q -m 'add foo in plain dir'"
  in_repo "git checkout -q -b work"
  in_repo "printf '' > nospacedir/a.js && git add -A && git commit -q -m 'remove foo'"

  run_surface_check --base trunk
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"foo"* ]]
}

# ============================================================
# TEST-F1: --base-omitted fallback range resolution (previously uncovered)
# ============================================================
# When --base is not given, cmd_surface_check falls back to `@{u}...HEAD`
# if an upstream tracking branch is configured, else `HEAD~1...HEAD`. Both
# branches of this fallback had zero prior coverage.

@test "TEST-F1: --base omitted with an upstream configured uses @{u}...HEAD" {
  make_repo
  # make_repo already wires a bare "remote" as origin with origin/HEAD at
  # trunk; explicitly set trunk's upstream tracking branch to exercise the
  # `@{u}` resolution path.
  in_repo "git branch --set-upstream-to=origin/trunk trunk"
  in_repo "cat > a.js <<'JSEOF'
export function foo() { return 1; }
JSEOF
git add -A && git commit -q -m 'add foo' && git push -q origin trunk"
  in_repo "printf '' > a.js && git add -A && git commit -q -m 'remove foo, not pushed'"

  run_surface_check
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"foo"* ]]
}

@test "TEST-F1: --base omitted with no upstream falls back to HEAD~1...HEAD" {
  make_repo --no-resolvable-base
  in_repo "cat > a.js <<'JSEOF'
export function foo() { return 1; }
JSEOF
git add -A && git commit -q -m 'add foo'"
  run_in_repo "git rev-parse -q --verify '@{u}'"
  [ "$status" -ne 0 ]
  in_repo "printf '' > a.js && git add -A && git commit -q -m 'remove foo'"

  run_surface_check
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"foo"* ]]
}

# ============================================================
# usage / dispatch
# ============================================================

@test "cleanup: unknown argument exits 2" {
  make_repo
  run_hook cleanup --bogus
  [ "$status" -eq 2 ]
}

@test "prescreen: missing subcommand prints usage and exits 2" {
  make_repo
  run --separate-stderr bash -c "cd '$REPO' && bash '$HOOK'"
  [ "$status" -eq 2 ]
}

@test "prescreen: JSON output is a single parseable document on stdout, diagnostics only on stderr" {
  make_repo --todo-comments 1
  run_hook cleanup --json
  [ "$status" -eq 0 ]
  run jq -e . <<<"$output"
  [ "$status" -eq 0 ]
}

@test "surface-check: not inside a git work tree exits 2 (run error, not a verdict — F3)" {
  local outside="$BATS_TEST_TMPDIR/not-a-repo"
  mkdir -p "$outside"
  run --separate-stderr bash -c "cd '$outside' && bash '$HOOK' surface-check --base HEAD"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"not inside a git work tree"* ]]
}
