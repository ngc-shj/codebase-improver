#!/usr/bin/env bats
# Tests for hooks/improve-state.sh (C1) — the single owner of the improve
# config/state files. Fixtures are DERIVED from the C9 config schema
# (jq -nc), never touching real $HOME state (IMPROVE_CONFIG/IMPROVE_STATE
# env overrides); every time-dependent case is pinned via IMPROVE_NOW
# (epoch seconds) — no test depends on the host's real clock. The hook is
# always invoked as a subprocess (run bash "$HOOK" ...) from inside a
# throwaway git repo created fresh per test, so the repo-key derivation
# (`git rev-parse --show-toplevel`) is deterministic and isolated.
#
# NOTE: whenever a test needs more than one `run jq ... <<<"$output"`
# assertion against the SAME captured document, the document is first
# saved to a local variable (e.g. `local doc="$output"`) before the next
# `run` call — reusing `$output` directly across chained `run` calls is
# unsafe since each `run` reassigns it.

bats_require_minimum_version 1.5.0

HOOK="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/hooks/improve-state.sh"

NOW=1752300000
NOW_ISO="2025-07-12T06:00:00Z"

iso_of() { jq -nr --argjson n "$1" '$n | todate'; }

setup() {
  CONFIG="$BATS_TEST_TMPDIR/improve.config.json"
  STATE="$BATS_TEST_TMPDIR/state/improve.json"
  mkdir -p "$BATS_TEST_TMPDIR/state"

  REPO="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$REPO"
  git -C "$REPO" init -q
  git -C "$REPO" config user.email "test@example.com"
  git -C "$REPO" config user.name "Test"
}

run_state() {
  IMPROVE_NOW="$NOW" IMPROVE_CONFIG="$CONFIG" IMPROVE_STATE="$STATE" \
    run --separate-stderr env -C "$REPO" bash "$HOOK" "$@"
}

run_state_at() {
  local at="$1"; shift
  IMPROVE_NOW="$at" IMPROVE_CONFIG="$CONFIG" IMPROVE_STATE="$STATE" \
    run --separate-stderr env -C "$REPO" bash "$HOOK" "$@"
}

write_config() {
  printf '%s' "$1" > "$CONFIG"
}

# ============================================================
# config: defaults without config
# ============================================================

@test "config: absent config file yields built-in defaults, exit 0" {
  run_state config --json
  [ "$status" -eq 0 ]
  local doc="$output"
  run jq -e '.tasks.cleanup == true and .tasks.coverage == true' <<<"$doc"
  [ "$status" -eq 0 ]
  run jq -e '.budgets == {max_prs_per_run:1, max_files_per_pr:5, max_lines_per_pr:200, max_candidates_shortlist:5}' <<<"$doc"
  [ "$status" -eq 0 ]
  run jq -e '.self_review == "agent-review"' <<<"$doc"
  [ "$status" -eq 0 ]
  run jq -e '.enabled == true' <<<"$doc"
  [ "$status" -eq 0 ]
}

# ============================================================
# config: merge defaults + repo overrides
# ============================================================

@test "config: repo override merges over defaults (exact toplevel path key)" {
  write_config "$(jq -nc --arg repo "$REPO" '
    {version:1,
     defaults:{tasks:{cleanup:true,coverage:true},
               budgets:{max_prs_per_run:1,max_files_per_pr:5,max_lines_per_pr:200,max_candidates_shortlist:5},
               self_review:"agent-review"},
     repos:{($repo):{enabled:true, base_branch:"trunk", verify:["lint","test"], coverage_command:"go test ./..."}}}')"

  run_state config --json
  [ "$status" -eq 0 ]
  local doc="$output"
  run jq -e '.base_branch == "trunk"' <<<"$doc"
  [ "$status" -eq 0 ]
  run jq -e '.verify == ["lint","test"]' <<<"$doc"
  [ "$status" -eq 0 ]
  run jq -e '.coverage_command == "go test ./..."' <<<"$doc"
  [ "$status" -eq 0 ]
}

@test "config: defaults.budgets partial override merges field-by-field over built-in defaults" {
  write_config "$(jq -nc '
    {version:1, defaults:{budgets:{max_prs_per_run:3}}, repos:{}}')"

  run_state config --json
  [ "$status" -eq 0 ]
  run jq -e '.budgets.max_prs_per_run == 3 and .budgets.max_files_per_pr == 5' <<<"$output"
  [ "$status" -eq 0 ]
}

@test "config: unknown key under defaults is dropped, with stderr note" {
  write_config "$(jq -nc '{version:1, defaults:{evil_key:"x"}, repos:{}}')"
  run_state config --json
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"evil_key"* ]]
}

@test "config: unknown key under repos.<path> is dropped, with stderr note" {
  write_config "$(jq -nc --arg repo "$REPO" '{version:1, defaults:{}, repos:{($repo):{unknown_key:true}}}')"
  run_state config --json
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"unknown_key"* ]]
}

# ============================================================
# config: enabled:false -> exit 3
# ============================================================

@test "config: enabled:false for CWD repo exits 3 and still reports enabled:false in the JSON" {
  write_config "$(jq -nc --arg repo "$REPO" '{version:1, defaults:{}, repos:{($repo):{enabled:false}}}')"
  run_state config --json
  [ "$status" -eq 3 ]
  run jq -e '.enabled == false' <<<"$output"
  [ "$status" -eq 0 ]
}

@test "config: enabled:false for a DIFFERENT repo path does not opt out the CWD repo" {
  write_config "$(jq -nc '{version:1, defaults:{}, repos:{"/some/other/repo":{enabled:false}}}')"
  run_state config --json
  [ "$status" -eq 0 ]
  run jq -e '.enabled == true' <<<"$output"
  [ "$status" -eq 0 ]
}

# ============================================================
# trust gate — symlinked config/state treated as absent
# ============================================================

@test "trust: symlinked config file is treated as absent (defaults used)" {
  local real="$BATS_TEST_TMPDIR/real-config.json"
  write_config "$(jq -nc --arg repo "$REPO" '{version:1, defaults:{}, repos:{($repo):{enabled:false}}}')"
  mv "$CONFIG" "$real"
  ln -s "$real" "$CONFIG"

  run_state config --json
  [ "$status" -eq 0 ]
  run jq -e '.enabled == true' <<<"$output"
  [ "$status" -eq 0 ]
}

@test "trust: symlinked state file is treated as absent for reads (show emits fresh state)" {
  run_state mark-run
  [ "$status" -eq 0 ]
  local real="$BATS_TEST_TMPDIR/state/real-state.json"
  mv "$STATE" "$real"
  ln -s "$real" "$STATE"

  run_state show --json
  [ "$status" -eq 0 ]
  local doc="$output" errout="$stderr"
  run jq -e '.repos == {}' <<<"$doc"
  [ "$status" -eq 0 ]
  [[ "$errout" == *"trust gate"* ]]
}

@test "trust: write through a symlinked state file is refused, real target untouched" {
  local real="$BATS_TEST_TMPDIR/state/real-state.json"
  jq -nc '{version:1, repos:{}}' > "$real"
  ln -s "$real" "$STATE"

  local before
  before=$(cat "$real")

  run_state mark-run
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"refusing to write through symlinked state file"* ]]
  [ "$(cat "$real")" = "$before" ]
  [ -L "$STATE" ]
}

# ============================================================
# corrupt state — quarantine + reseed
# ============================================================

@test "corrupt state: invalid JSON is quarantined and reseeded, exit 0, stderr note" {
  mkdir -p "$(dirname "$STATE")"
  printf '{not valid json' > "$STATE"

  run_state show --json
  [ "$status" -eq 0 ]
  local doc="$output" errout="$stderr"
  run jq -e '.version == 1 and .repos == {}' <<<"$doc"
  [ "$status" -eq 0 ]
  [[ "$errout" == *"corrupt"* ]]

  local quarantine_count
  quarantine_count=$(find "$(dirname "$STATE")" -maxdepth 1 -name "$(basename "$STATE").corrupt.*" | wc -l)
  [ "$quarantine_count" -ge 1 ]
}

@test "corrupt state (T-F4): two corruptions under the same pinned IMPROVE_NOW produce two distinct quarantine files" {
  mkdir -p "$(dirname "$STATE")"

  # First corruption + reseed, both under the SAME pinned clock (run_state
  # always uses $NOW) — the quarantine filename must not collide on epoch
  # seconds alone.
  printf '{not valid json (first)' > "$STATE"
  run_state show --json
  [ "$status" -eq 0 ]

  # Second corruption + reseed, same pinned clock second.
  printf '{not valid json (second)' > "$STATE"
  run_state show --json
  [ "$status" -eq 0 ]

  local quarantine_count
  quarantine_count=$(find "$(dirname "$STATE")" -maxdepth 1 -name "$(basename "$STATE").corrupt.*" | wc -l)
  [ "$quarantine_count" -eq 2 ]
}

# ============================================================
# ledger CRUD
# ============================================================

@test "ledger: empty ledger for a fresh repo" {
  run_state ledger --json
  [ "$status" -eq 0 ]
  run jq -e '. == {shipped:{}, declined:{}}' <<<"$output"
  [ "$status" -eq 0 ]
}

@test "ledger: mark-shipped records {pr, at} under shipped[id]" {
  run_state mark-shipped 0123456789abcdef --pr https://example.com/pr/1
  [ "$status" -eq 0 ]
  run_state ledger --json
  [ "$status" -eq 0 ]
  local doc="$output"
  run jq -e '.shipped["0123456789abcdef"].pr == "https://example.com/pr/1"' <<<"$doc"
  [ "$status" -eq 0 ]
  run jq -e --arg at "$NOW_ISO" '.shipped["0123456789abcdef"].at == $at' <<<"$doc"
  [ "$status" -eq 0 ]
}

@test "ledger: mark-declined without --days records until:null (permanent decline)" {
  run_state mark-declined fedcba9876543210 --reason "not worth it"
  [ "$status" -eq 0 ]
  run_state ledger --json
  [ "$status" -eq 0 ]
  local doc="$output"
  run jq -e '.declined["fedcba9876543210"].reason == "not worth it"' <<<"$doc"
  [ "$status" -eq 0 ]
  run jq -e '.declined["fedcba9876543210"].until == null' <<<"$doc"
  [ "$status" -eq 0 ]
}

# ============================================================
# mark-declined --days until arithmetic
# ============================================================

@test "mark-declined: --days N sets until = now + N*86400 (exact arithmetic)" {
  run_state mark-declined fedcba9876543210 --reason "flaky" --days 3
  [ "$status" -eq 0 ]
  run_state ledger --json
  [ "$status" -eq 0 ]
  run jq -r '.declined["fedcba9876543210"].until' <<<"$output"
  [ "$output" = "$(iso_of "$((NOW + 3 * 86400))")" ]
}

@test "mark-declined: --days 0 sets until = now (already-expired boundary)" {
  run_state mark-declined fedcba9876543210 --reason "flaky" --days 0
  [ "$status" -eq 0 ]
  run_state ledger --json
  [ "$status" -eq 0 ]
  run jq -r '.declined["fedcba9876543210"].until' <<<"$output"
  [ "$output" = "$NOW_ISO" ]
}

@test "mark-declined: non-numeric --days exits 2, state untouched" {
  run_state mark-run
  [ "$status" -eq 0 ]
  local before
  before=$(cat "$STATE")

  run_state mark-declined fedcba9876543210 --reason "flaky" --days abc
  [ "$status" -eq 2 ]
  [ "$(cat "$STATE")" = "$before" ]
}

@test "ledger --json: expired-until vs future-until are distinguishable from the raw ledger" {
  # Past decline: seeded far in the past with a short --days window, so
  # `until` is already behind the fixed clock NOW used by the assertion.
  run_state_at "$((NOW - 100 * 86400))" mark-declined 1111111111111111 --reason "old, expired" --days 1
  [ "$status" -eq 0 ]
  # Future decline: seeded now with a long --days window.
  run_state mark-declined 2222222222222222 --reason "recent, still declined" --days 30
  [ "$status" -eq 0 ]

  run_state ledger --json
  [ "$status" -eq 0 ]
  local ledger="$output"

  run jq -e --argjson now "$NOW" \
    '(.declined["1111111111111111"].until | fromdateiso8601) < $now' <<<"$ledger"
  [ "$status" -eq 0 ]
  run jq -e --argjson now "$NOW" \
    '(.declined["2222222222222222"].until | fromdateiso8601) > $now' <<<"$ledger"
  [ "$status" -eq 0 ]
}

# ============================================================
# id validation chokepoint
# ============================================================

@test "id validation: mark-shipped with non-hex id exits 2, state untouched" {
  run_state mark-run
  [ "$status" -eq 0 ]
  local before
  before=$(cat "$STATE")

  run_state mark-shipped nothexnothexnoth --pr https://example.com/pr/1
  [ "$status" -eq 2 ]
  [ "$(cat "$STATE")" = "$before" ]
}

@test "id validation: mark-shipped with wrong-length id (15 hex chars) exits 2, state untouched" {
  run_state mark-run
  [ "$status" -eq 0 ]
  local before
  before=$(cat "$STATE")

  run_state mark-shipped 0123456789abcde --pr https://example.com/pr/1
  [ "$status" -eq 2 ]
  [ "$(cat "$STATE")" = "$before" ]
}

@test "id validation: mark-shipped with wrong-length id (17 hex chars) exits 2, state untouched" {
  run_state mark-run
  [ "$status" -eq 0 ]
  local before
  before=$(cat "$STATE")

  run_state mark-shipped 0123456789abcdef0 --pr https://example.com/pr/1
  [ "$status" -eq 2 ]
  [ "$(cat "$STATE")" = "$before" ]
}

@test "id validation: mark-shipped with uppercase hex id exits 2, state untouched" {
  run_state mark-run
  [ "$status" -eq 0 ]
  local before
  before=$(cat "$STATE")

  run_state mark-shipped 0123456789ABCDEF --pr https://example.com/pr/1
  [ "$status" -eq 2 ]
  [ "$(cat "$STATE")" = "$before" ]
}

@test "id validation: mark-declined with bad id exits 2, state untouched" {
  run_state mark-run
  [ "$status" -eq 0 ]
  local before
  before=$(cat "$STATE")

  run_state mark-declined bad-id --reason "x"
  [ "$status" -eq 2 ]
  [ "$(cat "$STATE")" = "$before" ]
}

# ============================================================
# budget clamping
# ============================================================

@test "config --json: over-ceiling budgets are clamped to their hard ceilings, with stderr note" {
  write_config "$(jq -nc '
    {version:1,
     defaults:{budgets:{max_prs_per_run:100, max_files_per_pr:999,
                        max_lines_per_pr:99999, max_candidates_shortlist:500}},
     repos:{}}')"

  run_state config --json
  [ "$status" -eq 0 ]
  local doc="$output" errout="$stderr"
  run jq -e '.budgets == {max_prs_per_run:5, max_files_per_pr:20, max_lines_per_pr:1000, max_candidates_shortlist:20}' <<<"$doc"
  [ "$status" -eq 0 ]
  [[ "$errout" == *"max_prs_per_run"*"clamped to 5"* ]]
  [[ "$errout" == *"max_files_per_pr"*"clamped to 20"* ]]
  [[ "$errout" == *"max_lines_per_pr"*"clamped to 1000"* ]]
  [[ "$errout" == *"max_candidates_shortlist"*"clamped to 20"* ]]
}

@test "config --json: under-ceiling budgets pass through unclamped, no stderr note" {
  write_config "$(jq -nc '
    {version:1,
     defaults:{budgets:{max_prs_per_run:2, max_files_per_pr:10,
                        max_lines_per_pr:500, max_candidates_shortlist:8}},
     repos:{}}')"

  run_state config --json
  [ "$status" -eq 0 ]
  local doc="$output" errout="$stderr"
  run jq -e '.budgets == {max_prs_per_run:2, max_files_per_pr:10, max_lines_per_pr:500, max_candidates_shortlist:8}' <<<"$doc"
  [ "$status" -eq 0 ]
  [[ "$errout" != *"clamped"* ]]
}

# ============================================================
# shipped/declined ledger exclusivity, both directions
# ============================================================

@test "exclusivity: mark-declined on an already-shipped id exits 2, state untouched" {
  run_state mark-shipped 0123456789abcdef --pr https://example.com/pr/1
  [ "$status" -eq 0 ]
  local before
  before=$(cat "$STATE")

  run_state mark-declined 0123456789abcdef --reason "changed my mind"
  [ "$status" -eq 2 ]
  [ "$(cat "$STATE")" = "$before" ]
}

@test "exclusivity: mark-shipped on a declined id removes the declined entry atomically" {
  run_state mark-declined fedcba9876543210 --reason "not now" --days 3
  [ "$status" -eq 0 ]
  run_state ledger --json
  [ "$status" -eq 0 ]
  run jq -e '.declined | has("fedcba9876543210")' <<<"$output"
  [ "$status" -eq 0 ]

  run_state mark-shipped fedcba9876543210 --pr https://example.com/pr/2
  [ "$status" -eq 0 ]

  run_state ledger --json
  [ "$status" -eq 0 ]
  local doc="$output"
  run jq -e '.declined | has("fedcba9876543210") | not' <<<"$doc"
  [ "$status" -eq 0 ]
  run jq -e '.shipped["fedcba9876543210"].pr == "https://example.com/pr/2"' <<<"$doc"
  [ "$status" -eq 0 ]
}

# ============================================================
# mark-run
# ============================================================

@test "mark-run: stamps last_run for the CWD repo (ISO from IMPROVE_NOW)" {
  run_state mark-run
  [ "$status" -eq 0 ]
  run_state show --json
  [ "$status" -eq 0 ]
  run jq -r --arg repo "$REPO" '.repos[$repo].last_run' <<<"$output"
  [ "$output" = "$NOW_ISO" ]
}

@test "mark-run: creates the repo entry with empty shipped/declined when absent" {
  run_state mark-run
  [ "$status" -eq 0 ]
  run_state show --json
  [ "$status" -eq 0 ]
  run jq -e --arg repo "$REPO" '.repos[$repo].shipped == {} and .repos[$repo].declined == {}' <<<"$output"
  [ "$status" -eq 0 ]
}

# ============================================================
# usage errors
# ============================================================

@test "usage: unknown subcommand exits 2" {
  run_state bogus-subcommand
  [ "$status" -eq 2 ]
}

@test "usage: mark-shipped without --pr exits 2, state untouched" {
  run_state mark-run
  [ "$status" -eq 0 ]
  local before
  before=$(cat "$STATE")

  run_state mark-shipped 0123456789abcdef
  [ "$status" -eq 2 ]
  [ "$(cat "$STATE")" = "$before" ]
}

@test "usage: mark-declined without --reason exits 2, state untouched" {
  run_state mark-run
  [ "$status" -eq 0 ]
  local before
  before=$(cat "$STATE")

  run_state mark-declined 0123456789abcdef
  [ "$status" -eq 2 ]
  [ "$(cat "$STATE")" = "$before" ]
}
