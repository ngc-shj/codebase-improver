#!/usr/bin/env bats
# Tests for hooks/improve-rollback.sh (C8/F9) — the rollback primitive.
# Every repo fixture is built via tests/fixtures/make-target-repo.sh (C10);
# the default base branch is "trunk" (no `main` hardcoding anywhere).
#
# RT8 discipline: assertions target repo STATE, not just exit codes —
# current branch, `git branch --list` membership, `git status --porcelain`,
# and `git log` head after each run. Porcelain-empty assertions are scoped
# to non-sensitive-file fixtures only: the sensitive-file guard abort
# deliberately leaves the tree dirty (the documented C8 acceptance
# exception), and that dirtiness is itself asserted.
#
# The WIP-commit on the dirty-tree path is proven via the HEAD reflog
# ("commit: wip: discarded by improve-rollback") — the work branch is gone
# after a successful rollback, so its own log can no longer be inspected.

bats_require_minimum_version 1.5.0

HOOK="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/hooks/improve-rollback.sh"
FIXTURE_GEN="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)/fixtures/make-target-repo.sh"

setup() {
  REPO="$BATS_TEST_TMPDIR/repo"
}

make_repo() {
  bash "$FIXTURE_GEN" "$REPO" "$@" >/dev/null
}

# Run the rollback hook as a subprocess inside $REPO.
run_hook() {
  run --separate-stderr bash -c "cd '$REPO' && bash '$HOOK' \"\$@\"" _ "$@"
}

# Run an arbitrary shell snippet with CWD set to $REPO.
run_in_repo() {
  run bash -c "cd '$REPO' && $1"
}

in_repo() {
  (cd "$REPO" && eval "$1")
}

# Create a work branch off the current branch (trunk in the default
# fixture) and leave HEAD on it.
make_work_branch() {
  in_repo "git checkout -q -b '$1'"
}

# ============================================================
# green path
# ============================================================

@test "green path: committed work branch is deleted, orig restored, porcelain empty" {
  make_repo
  make_work_branch "improve/2026-07-13-green"
  in_repo "echo change >> src/main.txt && git add -A && git commit -q -m 'candidate change'"

  run_hook --orig trunk --work improve/2026-07-13-green
  [ "$status" -eq 0 ]

  run_in_repo "git branch --show-current"
  [ "$output" = "trunk" ]
  run_in_repo "git branch --list 'improve/2026-07-13-green'"
  [ -z "$output" ]
  run_in_repo "git status --porcelain"
  [ -z "$output" ]
}

@test "green path: --record file matching --work is accepted" {
  make_repo
  make_work_branch "improve/2026-07-13-rec"
  local record="$BATS_TEST_TMPDIR/run-record"
  {
    echo "work=improve/2026-07-13-rec"
    echo "created_from=$(in_repo 'git rev-parse HEAD')"
  } > "$record"

  run_hook --orig trunk --work improve/2026-07-13-rec --record "$record"
  [ "$status" -eq 0 ]

  run_in_repo "git branch --show-current"
  [ "$output" = "trunk" ]
  run_in_repo "git branch --list 'improve/2026-07-13-rec'"
  [ -z "$output" ]
}

# ============================================================
# dirty-tree path (RT8: WIP-commit proven, then state fully restored)
# ============================================================

@test "dirty tree: uncommitted change is WIP-committed then discarded with the branch; orig restored, porcelain empty" {
  make_repo
  make_work_branch "improve/2026-07-13-dirty"
  in_repo "echo uncommitted >> src/main.txt"

  run_in_repo "git status --porcelain"
  [ -n "$output" ]

  run_hook --orig trunk --work improve/2026-07-13-dirty
  [ "$status" -eq 0 ]

  # RT8 state assertions: restored exactly.
  run_in_repo "git branch --show-current"
  [ "$output" = "trunk" ]
  run_in_repo "git branch --list 'improve/2026-07-13-dirty'"
  [ -z "$output" ]
  run_in_repo "git status --porcelain"
  [ -z "$output" ]

  # The WIP commit really happened (no reset/stash path): HEAD reflog
  # carries the WIP commit made on the now-deleted work branch.
  run_in_repo "git reflog | grep -c 'wip: discarded by improve-rollback'"
  [ "$output" -ge 1 ]

  # The discarded change never reached trunk.
  run_in_repo "grep -c uncommitted src/main.txt || true"
  [ "$output" = "0" ]
}

# ============================================================
# refusal cases — each exits 2 with NOTHING deleted/committed/switched
# ============================================================

@test "refusal: --work equals --orig exits 2, nothing changed" {
  make_repo
  local head_before
  head_before=$(in_repo 'git rev-parse HEAD')

  run_hook --orig trunk --work trunk
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"--work equals --orig"* ]]

  run_in_repo "git branch --show-current"
  [ "$output" = "trunk" ]
  [ "$(in_repo 'git rev-parse HEAD')" = "$head_before" ]
}

@test "refusal: --work equals --base exits 2, nothing changed" {
  make_repo
  make_work_branch "improve/2026-07-13-x"
  in_repo "git checkout -q trunk"

  run_hook --orig trunk --work improve/2026-07-13-x --base improve/2026-07-13-x
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"--work equals --base"* ]]

  # Work branch still exists; still on trunk.
  run_in_repo "git branch --list 'improve/2026-07-13-x'"
  [ -n "$output" ]
  run_in_repo "git branch --show-current"
  [ "$output" = "trunk" ]
}

@test "refusal: missing --orig branch exits 2; work branch STILL EXISTS, dirty tree untouched" {
  make_repo
  make_work_branch "improve/2026-07-13-keep"
  in_repo "echo pending >> src/main.txt"

  run_hook --orig no-such-branch --work improve/2026-07-13-keep
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"--orig branch does not exist"* ]]

  # Nothing deleted, nothing committed, no branch switch.
  run_in_repo "git branch --list 'improve/2026-07-13-keep'"
  [ -n "$output" ]
  run_in_repo "git branch --show-current"
  [ "$output" = "improve/2026-07-13-keep" ]
  run_in_repo "git status --porcelain"
  [ -n "$output" ]
}

@test "refusal: nonexistent --work branch exits 2, nothing changed" {
  make_repo
  run_hook --orig trunk --work improve/never-created
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"--work branch does not exist"* ]]

  run_in_repo "git branch --show-current"
  [ "$output" = "trunk" ]
}

@test "refusal: --record file missing exits 2, nothing changed" {
  make_repo
  make_work_branch "improve/2026-07-13-norec"

  run_hook --orig trunk --work improve/2026-07-13-norec --record "$BATS_TEST_TMPDIR/no-such-record"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"--record file missing or unreadable"* ]]

  run_in_repo "git branch --list 'improve/2026-07-13-norec'"
  [ -n "$output" ]
  run_in_repo "git branch --show-current"
  [ "$output" = "improve/2026-07-13-norec" ]
}

@test "refusal: --record work= mismatch exits 2, nothing changed" {
  make_repo
  make_work_branch "improve/2026-07-13-real"
  local record="$BATS_TEST_TMPDIR/run-record"
  {
    echo "work=improve/2026-07-13-DIFFERENT"
    echo "created_from=$(in_repo 'git rev-parse HEAD')"
  } > "$record"

  run_hook --orig trunk --work improve/2026-07-13-real --record "$record"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"does not confirm --work"* ]]

  run_in_repo "git branch --list 'improve/2026-07-13-real'"
  [ -n "$output" ]
  run_in_repo "git branch --show-current"
  [ "$output" = "improve/2026-07-13-real" ]
}

# ============================================================
# sensitive-file guard (SEC-R2-F2) — abort BEFORE any WIP-commit
# ============================================================

@test "sensitive guard: planted .env aborts with exit 3 — no commit, no branch switch, path (not content) on stderr, tree left dirty" {
  make_repo
  make_work_branch "improve/2026-07-13-secret"
  local secret_content="SECRET_TOKEN=hunter2-known-content-marker"
  in_repo "printf '%s\n' '$secret_content' > .env"
  in_repo "echo 'EXAMPLE_ONLY=placeholder' > .env.example"
  local head_before
  head_before=$(in_repo 'git rev-parse HEAD')

  run_hook --orig trunk --work improve/2026-07-13-secret
  # Distinct exit code (3), not the generic refusal (2).
  [ "$status" -eq 3 ]

  # stderr lists the .env path but NOT the .env.example control...
  [[ "$stderr" == *".env"* ]]
  [[ "$stderr" != *".env.example"* ]]
  # ...and never the file's contents.
  [[ "$stderr" != *"hunter2-known-content-marker"* ]]

  # git log unchanged: no WIP commit was made.
  [ "$(in_repo 'git rev-parse HEAD')" = "$head_before" ]
  run_in_repo "git log --format=%s -n 1"
  [[ "$output" != *"wip: discarded by improve-rollback"* ]]

  # Still on the work branch; branch not deleted.
  run_in_repo "git branch --show-current"
  [ "$output" = "improve/2026-07-13-secret" ]
  run_in_repo "git branch --list 'improve/2026-07-13-secret'"
  [ -n "$output" ]

  # C8 acceptance exception: the tree is deliberately left dirty.
  run_in_repo "git status --porcelain"
  [ -n "$output" ]
  [[ "$output" == *".env"* ]]
}

@test "sensitive guard control: .env.example alone does NOT trip the guard — rollback proceeds" {
  make_repo
  make_work_branch "improve/2026-07-13-example"
  in_repo "echo 'EXAMPLE_ONLY=placeholder' > .env.example"

  run_hook --orig trunk --work improve/2026-07-13-example
  [ "$status" -eq 0 ]

  run_in_repo "git branch --show-current"
  [ "$output" = "trunk" ]
  run_in_repo "git branch --list 'improve/2026-07-13-example'"
  [ -z "$output" ]
  run_in_repo "git status --porcelain"
  [ -z "$output" ]
}

@test "sensitive guard: other secret-shaped basenames (*.pem, id_rsa, credentials.json) are flagged" {
  make_repo
  make_work_branch "improve/2026-07-13-multi"
  in_repo "echo x > server.pem && echo x > id_rsa && echo x > credentials.json"

  run_hook --orig trunk --work improve/2026-07-13-multi
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"server.pem"* ]]
  [[ "$stderr" == *"id_rsa"* ]]
  [[ "$stderr" == *"credentials.json"* ]]

  run_in_repo "git branch --show-current"
  [ "$output" = "improve/2026-07-13-multi" ]
}

@test "sensitive guard (SEC-R3-CRIT-1): server.pem under a backslash-named directory still trips the guard" {
  # `git status --porcelain` (line-based, no -z) C-quotes any path containing
  # a backslash, so the old basename extraction produced a trailing quote
  # character and missed the *.pem suffix match — a silent guard bypass.
  # The -z NUL-separated rewrite never quotes paths, so this must abort.
  # The directory itself is committed first (a plain porcelain entry for an
  # untracked DIRECTORY only reports the directory path, not the file
  # inside it — an orthogonal git behavior, not what this fix addresses);
  # only server.pem is left dirty/untracked inside it.
  make_repo
  make_work_branch "improve/2026-07-13-backslash"
  in_repo "mkdir -p 'weird\\dir' && echo placeholder > 'weird\\dir/.gitkeep' && git add -A && git commit -q -m 'add weird dir'"
  in_repo "echo x > 'weird\\dir/server.pem'"

  run_hook --orig trunk --work improve/2026-07-13-backslash
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"server.pem"* ]]

  run_in_repo "git branch --show-current"
  [ "$output" = "improve/2026-07-13-backslash" ]
  run_in_repo "git status --porcelain"
  [ -n "$output" ]
}

@test "sensitive guard: staged rename to .env trips the guard (new-path record)" {
  make_repo
  make_work_branch "improve/2026-07-13-rename"
  in_repo "git mv src/main.txt .env"

  run_hook --orig trunk --work improve/2026-07-13-rename
  [ "$status" -eq 3 ]
  [[ "$stderr" == *".env"* ]]

  run_in_repo "git branch --show-current"
  [ "$output" = "improve/2026-07-13-rename" ]
}

# ============================================================
# --scan-only mode (pipeline.md Step 4 gate)
# ============================================================

@test "--scan-only: clean repo exits 0, silent" {
  make_repo
  run_hook --scan-only
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "--scan-only: planted .env exits 3 with the path on stderr, repo untouched" {
  make_repo
  in_repo "printf 'SECRET=x\n' > .env"
  local head_before
  head_before=$(in_repo 'git rev-parse HEAD')

  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *".env"* ]]

  [ "$(in_repo 'git rev-parse HEAD')" = "$head_before" ]
  run_in_repo "git branch --show-current"
  [ "$output" = "trunk" ]
  run_in_repo "git status --porcelain"
  [ -n "$output" ]
  [[ "$output" == *".env"* ]]
}

@test "--scan-only: unknown trailing argument exits 2" {
  make_repo
  run_hook --scan-only extra-arg
  [ "$status" -eq 2 ]
}

# ============================================================
# usage
# ============================================================

@test "usage: missing --work exits 2" {
  make_repo
  run_hook --orig trunk
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"--work is required"* ]]
}

@test "usage: unknown argument exits 2" {
  make_repo
  run_hook --orig trunk --work x --frobnicate y
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"unknown argument"* ]]
}
