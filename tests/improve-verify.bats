#!/usr/bin/env bats
# Tests for hooks/improve-verify.sh (C2) — precondition preflight, verify
# command resolver, and the baseline/post gate chokepoint (_run_gate, I1).
# Every fixture is built via the shared tests/fixtures/make-target-repo.sh
# generator (C10) so no gate path depends on a real toolchain (VE4).
#
# This suite does NOT hard-depend on hooks/improve-state.sh: config-tier
# resolve tests skip when it is absent, and all other tests point
# IMPROVE_CONFIG at a nonexistent path so the resolver's soft-dependency
# fallback (empty config -> lower tiers / built-in defaults) is exercised
# deterministically regardless of which batch landed first.
#
# Two bats/jq idioms this file follows throughout:
#  1. `run` sets $status/$output/$stderr in the CALLING shell — it must
#     never be invoked inside a `( )` subshell (the assignments would be
#     discarded). Every helper below runs the hook via
#     `bash -c "cd ... && ..."` as a single command line so `run` wraps
#     that one subprocess directly, in the test's own shell.
#  2. Once the hook's JSON is captured into $output, it is immediately
#     snapshotted into a local variable (e.g. `doc="$output"`) before any
#     `run jq ... <<<"$doc"` assertion — `run jq` itself overwrites
#     $output with jq's own result, so chaining multiple `run jq` calls
#     directly off $output only works for the FIRST one.

bats_require_minimum_version 1.5.0

HOOK="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/hooks/improve-verify.sh"
FIXTURE_GEN="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)/fixtures/make-target-repo.sh"
STATE_CLI="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/hooks/improve-state.sh"

# Every fixture-owned support path (stub bin, markers, bare remote) is a
# SIBLING of the repo dir per the generator's convention — teardown is
# implicit via $BATS_TEST_TMPDIR's own cleanup.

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

# Run the hook with an explicit config path override.
run_hook_cfg() {
  local cfg="$1"; shift
  run --separate-stderr bash -c "cd '$REPO' && IMPROVE_CONFIG='$cfg' bash '$HOOK' \"\$@\"" _ "$@"
}

# Run the hook with an explicit config path AND gate timeout override.
run_hook_cfg_timeout() {
  local cfg="$1" timeout="$2"; shift 2
  run --separate-stderr bash -c "cd '$REPO' && IMPROVE_CONFIG='$cfg' IMPROVE_GATE_TIMEOUT='$timeout' bash '$HOOK' \"\$@\"" _ "$@"
}

# Run the hook with EXTRACT_CI_CHECKS pointed at a stub script (tier 3 seam).
run_hook_ci_stub() {
  local stub="$1"; shift
  run --separate-stderr bash -c "cd '$REPO' && IMPROVE_CONFIG='$NOEXIST_CONFIG' EXTRACT_CI_CHECKS='$stub' bash '$HOOK' \"\$@\"" _ "$@"
}

# Run an arbitrary shell snippet with CWD set to $REPO (for git plumbing
# assertions), returning bats $status/$output.
run_in_repo() {
  run bash -c "cd '$REPO' && $1"
}

# jq -e/-r assertion helper against an explicit JSON string (never $output),
# so it is safe to call repeatedly in one test without clobbering anything.
assert_jq() {
  local doc="$1" filter="$2"
  run jq -e "$filter" <<<"$doc"
  [ "$status" -eq 0 ]
}

jq_field() {
  local doc="$1" filter="$2"
  jq -r "$filter" <<<"$doc"
}

# ============================================================
# preflight
# ============================================================

@test "preflight: green fixture is ok, reports base and remote" {
  make_repo
  run_hook preflight --json
  [ "$status" -eq 0 ]
  local doc="$output"
  assert_jq "$doc" '.ok == true and .failed == null'
  [ "$(jq_field "$doc" '.base')" = "trunk" ]
}

@test "preflight: dirty tree fails named dirty-tree" {
  make_repo
  echo "dirty" >> "$REPO/README.md"
  run_hook preflight --json
  [ "$status" -eq 1 ]
  [ "$(jq_field "$output" '.failed')" = "dirty-tree" ]
}

@test "preflight: detached HEAD fails named detached-head" {
  make_repo --detached-head
  run_hook preflight --json
  [ "$status" -eq 1 ]
  [ "$(jq_field "$output" '.failed')" = "detached-head" ]
}

@test "preflight: shallow clone fails named shallow-clone" {
  make_repo --shallow
  run_hook preflight --json
  [ "$status" -eq 1 ]
  [ "$(jq_field "$output" '.failed')" = "shallow-clone" ]
}

@test "preflight: no-resolvable-base fails ok:false failed:base-unresolvable, no side effects" {
  make_repo --no-resolvable-base
  local before after
  before=$(cd "$REPO" && git rev-parse HEAD)

  run_hook preflight --json
  [ "$status" -eq 1 ]
  local doc="$output"
  assert_jq "$doc" '.ok == false'
  [ "$(jq_field "$doc" '.failed')" = "base-unresolvable" ]
  assert_jq "$doc" '.base == null and .remote == null'

  after=$(cd "$REPO" && git rev-parse HEAD)
  [ "$before" = "$after" ]

  run_in_repo "git status --porcelain"
  [ -z "$output" ]
}

@test "preflight: base resolution on trunk fixture — resolves trunk, no main/master fallback, reports origin" {
  make_repo
  run_in_repo "git show-ref --verify --quiet refs/heads/main"
  [ "$status" -ne 0 ]
  run_in_repo "git show-ref --verify --quiet refs/heads/master"
  [ "$status" -ne 0 ]

  run_hook preflight --json
  [ "$status" -eq 0 ]
  local doc="$output"
  [ "$(jq_field "$doc" '.base')" = "trunk" ]
  [ "$(jq_field "$doc" '.remote')" = "origin" ]
}

# ============================================================
# resolve — tiers
# ============================================================

@test "resolve: tier 2 — executable scripts/pre-pr.sh wins over autodetect" {
  make_repo --with-pre-pr --with-package-json
  run_hook resolve --json
  [ "$status" -eq 0 ]
  local doc="$output"
  [ "$(jq_field "$doc" '.source')" = "pre-pr" ]
  assert_jq "$doc" '.commands == [{"name":"pre-pr","cmd":"scripts/pre-pr.sh"}]'
}

@test "resolve: tier 4 — package.json autodetect when no pre-pr script" {
  make_repo --with-package-json
  run_hook resolve --json
  [ "$status" -eq 0 ]
  local doc="$output"
  [ "$(jq_field "$doc" '.source')" = "autodetect" ]
  assert_jq "$doc" '[.commands[].name] == ["lint","test","build"]'
}

@test "resolve: tier precedence — pre-pr beats package.json even when both present" {
  make_repo --with-pre-pr --with-package-json
  run_hook resolve --json
  [ "$status" -eq 0 ]
  [ "$(jq_field "$output" '.source')" = "pre-pr" ]
}

@test "resolve: tier 1 — config verify array wins over everything (skipped if improve-state.sh absent)" {
  [ -f "$STATE_CLI" ] || skip "hooks/improve-state.sh not present in this environment (parallel batch)"
  make_repo --with-pre-pr --with-package-json
  local cfg="$BATS_TEST_TMPDIR/config.json"
  jq -nc --arg repo "$REPO" \
    '{version:1, defaults:{tasks:{cleanup:true,coverage:true},
      budgets:{max_prs_per_run:1,max_files_per_pr:5,max_lines_per_pr:200,max_candidates_shortlist:5},
      self_review:"agent-review"},
      repos:{($repo):{enabled:true, base_branch:null, verify:["echo one","echo two"], coverage_command:null}}}' \
    > "$cfg"

  run_hook_cfg "$cfg" resolve --json
  [ "$status" -eq 0 ]
  local doc="$output"
  [ "$(jq_field "$doc" '.source')" = "config" ]
  assert_jq "$doc" '[.commands[].cmd] == ["echo one","echo two"]'
}

@test "resolve: tier 3 — EXTRACT_CI_CHECKS stub used when no config/pre-pr/autodetect signal (T-F3)" {
  make_repo
  local stub="$BATS_TEST_TMPDIR/extract-ci-checks-stub.sh"
  {
    echo '#!/usr/bin/env bash'
    echo 'echo "echo ci-one"'
    echo 'echo "echo ci-two"'
  } > "$stub"
  chmod +x "$stub"

  run_hook_ci_stub "$stub" resolve --json
  [ "$status" -eq 0 ]
  local doc="$output"
  [ "$(jq_field "$doc" '.source')" = "ci" ]
  assert_jq "$doc" '[.commands[].cmd] == ["echo ci-one","echo ci-two"]'
  assert_jq "$doc" '[.commands[].name] == ["ci-1","ci-2"]'
}

@test "resolve: tier 3 — EXTRACT_CI_CHECKS stub emitting nothing falls through to autodetect/failure" {
  make_repo
  local stub="$BATS_TEST_TMPDIR/extract-ci-checks-empty.sh"
  {
    echo '#!/usr/bin/env bash'
    echo 'true'
  } > "$stub"
  chmod +x "$stub"

  run_hook_ci_stub "$stub" resolve --json
  [ "$status" -eq 0 ]
  local doc="$output"
  [ "$(jq_field "$doc" '.source')" = "autodetect" ]
  assert_jq "$doc" '.commands == []'
}

# ============================================================
# baseline
# ============================================================

@test "baseline: green — report shape (resolved.source, results fields, green:true)" {
  make_repo --with-package-json
  local out="$BATS_TEST_TMPDIR/baseline.json"
  run_hook baseline --out "$out"
  [ "$status" -eq 0 ]
  local doc
  doc=$(jq -c . "$out")
  [ "$(jq_field "$doc" '.resolved.source')" = "autodetect" ]
  assert_jq "$doc" '.results | length == 3'
  assert_jq "$doc" '.results[] | has("name") and has("cmd") and has("status") and has("log") and has("duration_s")'
  assert_jq "$doc" '.green == true'
  assert_jq "$doc" 'has("at")'
}

@test "baseline: red abort — exit 1, failing gate named in report" {
  make_repo --with-package-json --red-gate test
  local out="$BATS_TEST_TMPDIR/baseline.json"
  run_hook baseline --out "$out"
  [ "$status" -eq 1 ]
  local doc
  doc=$(jq -c . "$out")
  assert_jq "$doc" '.green == false'
  [ "$(jq_field "$doc" '.results[] | select(.status != 0) | .name')" = "test" ]
}

@test "baseline: --gate-exit 2 is uniformly red" {
  make_repo --with-package-json --red-gate build --gate-exit 2
  local out="$BATS_TEST_TMPDIR/baseline.json"
  run_hook baseline --out "$out"
  [ "$status" -eq 1 ]
  local doc
  doc=$(jq -c . "$out")
  [ "$(jq_field "$doc" '.results[] | select(.name == "build") | .status')" = "2" ]
  assert_jq "$doc" '.green == false'
}

@test "baseline: R44 pipe-proof — a gate whose command pipes internally is still recorded red" {
  [ -f "$STATE_CLI" ] || skip "hooks/improve-state.sh not present in this environment (parallel batch); pipe fixture needs config tier-1 to inject a raw pipe command"
  make_repo
  local cfg="$BATS_TEST_TMPDIR/config.json"
  jq -nc --arg repo "$REPO" \
    '{version:1, defaults:{tasks:{cleanup:true,coverage:true},
      budgets:{max_prs_per_run:1,max_files_per_pr:5,max_lines_per_pr:200,max_candidates_shortlist:5},
      self_review:"agent-review"},
      repos:{($repo):{enabled:true, base_branch:null, verify:["false | cat"], coverage_command:null}}}' \
    > "$cfg"
  local out="$BATS_TEST_TMPDIR/baseline.json"
  run_hook_cfg "$cfg" baseline --out "$out"
  [ "$status" -eq 1 ]
  local doc
  doc=$(jq -c . "$out")
  [ "$(jq_field "$doc" '.results[0].status')" != "0" ]
  assert_jq "$doc" '.green == false'
}

@test "baseline: timeout-as-red — IMPROVE_GATE_TIMEOUT=1 + sleeping stub yields status 124" {
  [ -f "$STATE_CLI" ] || skip "hooks/improve-state.sh not present in this environment (parallel batch); timeout fixture needs config tier-1 to inject a sleep command"
  make_repo
  local cfg="$BATS_TEST_TMPDIR/config.json"
  jq -nc --arg repo "$REPO" \
    '{version:1, defaults:{tasks:{cleanup:true,coverage:true},
      budgets:{max_prs_per_run:1,max_files_per_pr:5,max_lines_per_pr:200,max_candidates_shortlist:5},
      self_review:"agent-review"},
      repos:{($repo):{enabled:true, base_branch:null, verify:["sleep 5"], coverage_command:null}}}' \
    > "$cfg"
  local out="$BATS_TEST_TMPDIR/baseline.json"
  run_hook_cfg_timeout "$cfg" 1 baseline --out "$out"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.results[0].status' "$out")" = "124" ]
}

@test "baseline: --noisy-gate — log file preserves raw bytes including ANSI escape" {
  make_repo --with-package-json --red-gate test --noisy-gate
  local out="$BATS_TEST_TMPDIR/baseline.json"
  run_hook baseline --out "$out"
  [ "$status" -eq 1 ]
  local log
  log=$(jq -r '.results[] | select(.name == "test") | .log' "$out")
  [ -f "$log" ]
  run grep -c $'\033\[31m' "$log"
  [ "$status" -eq 0 ]
  [ "$output" -ge 1 ]
}

# ============================================================
# post
# ============================================================

@test "post: no regression — all green, exit 0" {
  make_repo --with-package-json
  local out="$BATS_TEST_TMPDIR/baseline.json"
  run_hook baseline --out "$out"
  [ "$status" -eq 0 ]

  run_hook post --baseline "$out" --json
  [ "$status" -eq 0 ]
  assert_jq "$output" '.green == true'
}

@test "post: newly-red command after baseline is a regression — exit 1" {
  make_repo --with-package-json
  local out="$BATS_TEST_TMPDIR/baseline.json"
  run_hook baseline --out "$out"
  [ "$status" -eq 0 ]

  # Flip the "test" stub to genuinely fail AFTER baseline recorded it green.
  cat > "${REPO}.stub-bin/test" <<STUB
#!/usr/bin/env bash
echo ran >> "${REPO}.markers/test.ran"
exit 1
STUB
  chmod +x "${REPO}.stub-bin/test"

  run_hook post --baseline "$out" --json
  [ "$status" -eq 1 ]
  local doc="$output"
  assert_jq "$doc" '.green == false'
  [ "$(jq_field "$doc" '.results[] | select(.name == "test") | .status')" != "0" ]
}

@test "post: doctored baseline containing a red entry is invalid — exit 2" {
  make_repo --with-package-json
  local out="$BATS_TEST_TMPDIR/baseline.json"
  run_hook baseline --out "$out"
  [ "$status" -eq 0 ]

  jq -c '.green = false | .results[0].status = 1' "$out" > "$BATS_TEST_TMPDIR/doctored.json"

  run_hook post --baseline "$BATS_TEST_TMPDIR/doctored.json" --json
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"invalid baseline"* ]]
}

@test "post: replays the recorded command list even after the resolvable command set changed (drift)" {
  make_repo --with-package-json
  local out="$BATS_TEST_TMPDIR/baseline.json"
  run_hook baseline --out "$out"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.resolved.source' "$out")" = "autodetect" ]

  rm "$REPO/package.json"

  run_hook post --baseline "$out" --json
  # post must still run the RECORDED npm-run commands (never re-resolve),
  # so results still name lint/test/build even though package.json is gone.
  assert_jq "$output" '[.results[].name] == ["lint","test","build"]'
}
