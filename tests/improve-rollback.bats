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
  local record="$BATS_TEST_TMPDIR/run-record"
  {
    echo "work=improve/2026-07-13-green"
    echo "created_from=$(in_repo 'git rev-parse HEAD~1')"
  } > "$record"

  run_hook --orig trunk --work improve/2026-07-13-green --record "$record"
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
  local record="$BATS_TEST_TMPDIR/run-record"
  {
    echo "work=improve/2026-07-13-dirty"
    echo "created_from=$(in_repo 'git rev-parse HEAD')"
  } > "$record"

  run_in_repo "git status --porcelain"
  [ -n "$output" ]

  run_hook --orig trunk --work improve/2026-07-13-dirty --record "$record"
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

@test "refusal (SEC-R4-CRIT-1): --record omitted entirely exits 2, nothing changed" {
  make_repo
  make_work_branch "improve/2026-07-13-norecord"

  run_hook --orig trunk --work improve/2026-07-13-norecord
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"--record is required"* ]]

  run_in_repo "git branch --list 'improve/2026-07-13-norecord'"
  [ -n "$output" ]
  run_in_repo "git branch --show-current"
  [ "$output" = "improve/2026-07-13-norecord" ]
  run_in_repo "git status --porcelain"
  [ -z "$output" ]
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

@test "refusal: --record created_from= missing exits 2, nothing changed" {
  make_repo
  make_work_branch "improve/2026-07-13-nocreated"
  local record="$BATS_TEST_TMPDIR/run-record"
  echo "work=improve/2026-07-13-nocreated" > "$record"

  run_hook --orig trunk --work improve/2026-07-13-nocreated --record "$record"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"created_from="*"missing or not a valid commit"* ]]

  run_in_repo "git branch --list 'improve/2026-07-13-nocreated'"
  [ -n "$output" ]
  run_in_repo "git branch --show-current"
  [ "$output" = "improve/2026-07-13-nocreated" ]
}

@test "refusal (SEC-R4-CRIT-1): created_from not an ancestor of work HEAD (rewritten history) exits 2" {
  make_repo
  # An unrelated commit on a throwaway branch off trunk: it exists (so the
  # "valid commit" check passes) but is NOT an ancestor of the work branch
  # created below — simulating a rewritten/foreign work-branch history that
  # merely happens to share the recorded branch name.
  make_work_branch "improve/2026-07-13-unrelated"
  in_repo "echo unrelated-branch-content >> src/main.txt && git add -A && git commit -q -m 'unrelated commit'"
  local foreign_sha
  foreign_sha=$(in_repo 'git rev-parse HEAD')
  in_repo "git checkout -q trunk"

  make_work_branch "improve/2026-07-13-rewrite"
  local record="$BATS_TEST_TMPDIR/run-record"
  {
    echo "work=improve/2026-07-13-rewrite"
    echo "created_from=$foreign_sha"
  } > "$record"

  run_hook --orig trunk --work improve/2026-07-13-rewrite --record "$record"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"does not descend from recorded created_from"* ]]

  run_in_repo "git branch --list 'improve/2026-07-13-rewrite'"
  [ -n "$output" ]
  run_in_repo "git branch --show-current"
  [ "$output" = "improve/2026-07-13-rewrite" ]
}

# ============================================================
# HEAD-not-on-work refusal (SEC-R4-CRIT-1) — the core Finding-1 fix:
# a repo verify command run mid-pipeline can switch branches; rollback must
# refuse rather than WIP-committing onto whatever is currently checked out.
# ============================================================

@test "refusal (SEC-R4-CRIT-1): HEAD on orig (not work) exits 2; orig UNCHANGED, work branch untouched" {
  make_repo
  make_work_branch "improve/2026-07-13-headdrift"
  local record="$BATS_TEST_TMPDIR/run-record"
  {
    echo "work=improve/2026-07-13-headdrift"
    echo "created_from=$(in_repo 'git rev-parse HEAD')"
  } > "$record"
  # Simulate a repo verify command switching HEAD back to the base branch
  # mid-run, and leave the work tree dirty as an arbitrary side effect would.
  in_repo "git checkout -q trunk"
  in_repo "echo unrelated-dirty-change >> README.md"
  local trunk_head_before
  trunk_head_before=$(in_repo 'git rev-parse trunk')

  run_hook --orig trunk --work improve/2026-07-13-headdrift --record "$record"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"HEAD is not on the work branch"* ]]

  # Core assertion: trunk's history is UNCHANGED — no WIP commit landed here.
  [ "$(in_repo 'git rev-parse trunk')" = "$trunk_head_before" ]
  # Work branch still exists, untouched.
  run_in_repo "git branch --list 'improve/2026-07-13-headdrift'"
  [ -n "$output" ]
  # The dirty change made on trunk is still uncommitted (nothing was
  # committed anywhere by rollback).
  run_in_repo "git status --porcelain"
  [ -n "$output" ]
  [[ "$output" == *"README.md"* ]]
  run_in_repo "git log --format=%s -n 1 trunk"
  [[ "$output" != *"wip: discarded by improve-rollback"* ]]
}

# ============================================================
# sensitive-file guard (SEC-R2-F2) — abort BEFORE any WIP-commit
# ============================================================

@test "sensitive guard: planted .env aborts with exit 3 — no commit, no branch switch, path (not content) on stderr, tree left dirty" {
  make_repo
  make_work_branch "improve/2026-07-13-secret"
  local record="$BATS_TEST_TMPDIR/run-record"
  {
    echo "work=improve/2026-07-13-secret"
    echo "created_from=$(in_repo 'git rev-parse HEAD')"
  } > "$record"
  local secret_content="SECRET_TOKEN=hunter2-known-content-marker"
  in_repo "printf '%s\n' '$secret_content' > .env"
  in_repo "echo 'EXAMPLE_ONLY=placeholder' > .env.example"
  local head_before
  head_before=$(in_repo 'git rev-parse HEAD')

  run_hook --orig trunk --work improve/2026-07-13-secret --record "$record"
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
  local record="$BATS_TEST_TMPDIR/run-record"
  {
    echo "work=improve/2026-07-13-example"
    echo "created_from=$(in_repo 'git rev-parse HEAD')"
  } > "$record"
  in_repo "echo 'EXAMPLE_ONLY=placeholder' > .env.example"

  run_hook --orig trunk --work improve/2026-07-13-example --record "$record"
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
  local record="$BATS_TEST_TMPDIR/run-record"
  {
    echo "work=improve/2026-07-13-multi"
    echo "created_from=$(in_repo 'git rev-parse HEAD')"
  } > "$record"
  in_repo "echo x > server.pem && echo x > id_rsa && echo x > credentials.json"

  run_hook --orig trunk --work improve/2026-07-13-multi --record "$record"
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
  local record="$BATS_TEST_TMPDIR/run-record"
  {
    echo "work=improve/2026-07-13-backslash"
    echo "created_from=$(in_repo 'git rev-parse HEAD')"
  } > "$record"
  in_repo "echo x > 'weird\\dir/server.pem'"

  run_hook --orig trunk --work improve/2026-07-13-backslash --record "$record"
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
  local record="$BATS_TEST_TMPDIR/run-record"
  {
    echo "work=improve/2026-07-13-rename"
    echo "created_from=$(in_repo 'git rev-parse HEAD')"
  } > "$record"
  in_repo "git mv src/main.txt .env"

  run_hook --orig trunk --work improve/2026-07-13-rename --record "$record"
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
# SEC-R4-MAJOR-1: --scan-only --base <ref> also scans the COMMITTED diff.
# A `.env`/`*.pem`/`credentials.json` committed on the work branch (by a
# self-review fix commit, or by an arbitrary repo verify/post-gate command)
# is invisible to a working-tree-only scan; the pipeline must gate the
# COMMITTED diff too before push (Step 7).
# ============================================================

@test "SEC-R4-MAJOR-1: committed .env vs base exits 3 via --scan-only --base --head, names .env" {
  make_repo
  make_work_branch "improve/2026-07-13-committed-env"
  in_repo "printf 'SECRET=x\n' > .env && git add -A && git commit -q -m 'oops committed secret'"

  # Working-tree is clean (the secret is committed, not dirty) — proves the
  # hit comes from the committed-range scan, not the porcelain scan.
  run_in_repo "git status --porcelain"
  [ -z "$output" ]

  run_hook --scan-only --base trunk --head improve/2026-07-13-committed-env
  [ "$status" -eq 3 ]
  [[ "$stderr" == *".env"* ]]

  # Repo untouched: still on the work branch, no new commits made.
  run_in_repo "git branch --show-current"
  [ "$output" = "improve/2026-07-13-committed-env" ]
}

@test "SEC-R4-MAJOR-1: committed server.pem via rename vs base is caught by --scan-only --base --head" {
  make_repo
  make_work_branch "improve/2026-07-13-committed-rename"
  in_repo "git mv src/main.txt server.pem && git commit -q -m 'renamed to a pem'"

  run_hook --scan-only --base trunk --head improve/2026-07-13-committed-rename
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"server.pem"* ]]
}

@test "SEC-R4-MAJOR-1: clean committed history and clean tree exits 0 via --scan-only --base --head" {
  make_repo
  make_work_branch "improve/2026-07-13-committed-clean"
  in_repo "echo change >> src/main.txt && git add -A && git commit -q -m 'ordinary change'"

  run_hook --scan-only --base trunk --head improve/2026-07-13-committed-clean
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "SEC-R4-MAJOR-1: working-tree-only mode (no --base) does NOT flag a committed secret (documented backward-compatible behavior)" {
  make_repo
  make_work_branch "improve/2026-07-13-committed-notflagged"
  in_repo "printf 'SECRET=x\n' > .env && git add -A && git commit -q -m 'oops committed secret'"

  # Without --base, --scan-only is working-tree-only; the pipeline itself is
  # responsible for passing --base at push time (Step 7). This is NOT a
  # bypass — cmd_rollback's own pre-WIP guard still scans the working tree
  # directly at rollback time, and Step 4's mid-run --scan-only call (no
  # --base) is unaffected since it runs before any commit exists.
  run_hook --scan-only
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "SEC-R5: --base without --head defaults to HEAD (documented backward-compatible behavior, HEAD still on work branch)" {
  # Labeled backward-compat case: a caller that supplies --base but omits
  # --head gets the pre-SEC-R5 behavior of scanning against ambient HEAD.
  # This is safe ONLY when HEAD genuinely is the work branch (no mid-run
  # branch switch) — pipeline.md Step 7 does not rely on this default; it
  # always passes --head <work-branch> explicitly (SEC-R5-CRIT-1).
  make_repo
  make_work_branch "improve/2026-07-14-head-default"
  in_repo "printf 'SECRET=x\n' > .env && git add -A && git commit -q -m 'oops committed secret'"

  run_hook --scan-only --base trunk
  [ "$status" -eq 3 ]
  [[ "$stderr" == *".env"* ]]
}

@test "SEC-R5: a secret present in BASE and deleted by the work branch is NOT flagged (base-preexisting, not introduced)" {
  # Corrected case (i) of the split ~556 test: the secret existed in <base>
  # BEFORE the work branch was created; the work branch's only touch is a
  # deletion. The work branch introduced nothing here — removing it is the
  # desired cleanup outcome and must not be punished by the guard that
  # exists to encourage exactly this kind of fix.
  make_repo
  in_repo "printf 'SECRET=x\n' > .env && git add -A && git commit -q -m 'secret already in base'"
  make_work_branch "improve/2026-07-14-base-preexisting-removed"
  in_repo "git rm -q .env && git commit -q -m 'remove pre-existing secret'"

  run_hook --scan-only --base trunk --head improve/2026-07-14-base-preexisting-removed
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "SEC-R5-CRIT-2: a secret ADDED then DELETED within the work branch IS flagged (introduced-then-deleted, range scan)" {
  # Corrected case (ii) of the split ~556 test: this is the RED-proof
  # scenario for SEC-R5-CRIT-2. The prior three-dot <base>...HEAD net-diff
  # design nets this to "no difference" and misses it, even though the
  # secret's blob is fully committed and reachable via
  # `git log -p trunk..HEAD`, and `git push` would ship it. A per-commit
  # range scan of <base>..<head> catches the introduction in the first
  # commit regardless of what the second commit does.
  make_repo
  make_work_branch "improve/2026-07-14-added-then-removed"
  in_repo "printf 'SECRET=x\n' > .env && git add -A && git commit -q -m 'add secret'"
  in_repo "git rm -q .env && git commit -q -m 'remove secret'"

  # Sanity: the secret blob is still reachable in the range's history.
  run_in_repo "git log -p trunk..HEAD"
  [[ "$output" == *"SECRET=x"* ]]

  run_hook --scan-only --base trunk --head improve/2026-07-14-added-then-removed
  [ "$status" -eq 3 ]
  [[ "$stderr" == *".env"* ]]
}

# ============================================================
# TEST-F2: cmd_scan_only outside a git work tree (previously uncovered)
# ============================================================

@test "TEST-F2: --scan-only outside a git work tree exits 2 with the expected stderr text" {
  local not_a_repo="$BATS_TEST_TMPDIR/not-a-repo"
  mkdir -p "$not_a_repo"

  run --separate-stderr bash -c "cd '$not_a_repo' && bash '$HOOK' --scan-only"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"not inside a git work tree"* ]]
}

# ============================================================
# SEC-F1: basename option-parsing bypass on leading-dash paths
# ============================================================
#
# `basename "$1"` (no `--`) misreads an argument that itself starts with
# '-' as an option; GNU basename then errors and $base is empty, so
# _is_sensitive_path's case statement matches nothing and the guard
# silently passes. `basename -- "$1"` fixes it. RED-proof (against the
# unfixed `basename "$1"` form, reproduced on a scratchpad copy outside
# this suite): `bash improve-rollback.sh --scan-only` in a repo with a
# root-level `-id_rsa.pem` exits 0 and prints nothing, instead of 3.

@test "SEC-F1: --scan-only flags a root-level leading-dash id_rsa file (exit 3, path on stderr)" {
  make_repo
  in_repo "printf 'fakekey\n' > ./-id_rsa.pem"

  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"id_rsa.pem"* ]]

  run_in_repo "git status --porcelain"
  [ -n "$output" ]
}

@test "SEC-F1 control: a leading-dash secret nested under a directory is flagged (dir/-secret.key)" {
  # Unlike the root-level case, "dir/-secret.key" never hits GNU basename's
  # option-parsing path (the argument itself does not start with '-'), so
  # this case already passed pre-fix. Kept as a regression control proving
  # the -- addition doesn't change this already-correct behavior.
  make_repo
  in_repo "mkdir -p dir && echo placeholder > dir/.gitkeep && git add -A && git commit -q -m 'add dir'"
  in_repo "printf 'fakekey\n' > 'dir/-secret.key'"

  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"secret.key"* ]]
}

@test "SEC-F1: --scan-only still exits 0 on a literal '--' filename with no sensitive shape" {
  # basename -- "--" is the documented edge case the -- fix must not break:
  # a real filename that is literally "--" is a legitimate (if unusual)
  # non-sensitive path and must not trip the guard nor error out.
  make_repo
  in_repo "printf 'not secret\n' > ./--"

  run_hook --scan-only
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

# ============================================================
# SEC-F2: embedded-newline path bypass under porcelain -z
# ============================================================
#
# `git status --porcelain -z` does not escape a literal newline byte inside
# a path — only the NUL record terminator delimits entries. The
# case-pattern match in _is_sensitive_path is anchored to the whole
# basename string, so "safe.txt<NL>id_rsa" starts with "safe.txt" and
# matches nothing, silently bypassing the guard. Fail-closed fix: any
# porcelain path containing a raw newline is flagged unconditionally.
# RED-proof (against the unfixed code, reproduced on a scratchpad copy):
# `bash improve-rollback.sh --scan-only` against a working tree containing
# a file named "safe<NL>id_rsa" exits 0, instead of 3.

@test "SEC-F2: --scan-only flags a path with an embedded newline ending in id_rsa (exit 3)" {
  make_repo
  # Build the newline-named file directly (avoids quoting issues with a
  # literal newline inside the bats snippet passed through in_repo/eval).
  local newline_name
  newline_name=$(printf 'safe\nid_rsa')
  touch "$REPO/$newline_name" || skip "filesystem/git rejected an embedded-newline filename"

  run_in_repo "git status --porcelain -z | tr '\\0' '|' | grep -q 'id_rsa'"
  [ "$status" -eq 0 ] || skip "git did not report the embedded-newline path as expected"

  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"id_rsa"* ]]
}

@test "SEC-F2 control: a normal path ending in id_rsa (no newline) is still flagged the ordinary way" {
  make_repo
  in_repo "printf 'fakekey\n' > id_rsa"

  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"id_rsa"* ]]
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

# ============================================================
# sensitive-file guard: trailing-char anchor evasion (Round-3 SEC)
# suffix/exact-anchored patterns (*.pem, credentials.json) only fire on the
# exact tail; a decorated name like "server.pem " or "credentials.json." must
# still trip the guard after trailing whitespace/dots are normalized away.
# ============================================================

@test "sensitive guard: trailing space on server.pem still trips (exit 3)" {
  make_repo
  in_repo "touch -- 'server.pem '"
  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"server.pem"* ]]
}

@test "sensitive guard: trailing dot on credentials.json still trips (exit 3)" {
  make_repo
  in_repo "touch -- 'credentials.json.'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
}

@test "sensitive guard: trailing dots+spaces on a .pem still trips (exit 3)" {
  make_repo
  in_repo "touch -- 'id.key. '"
  run_hook --scan-only
  [ "$status" -eq 3 ]
}

@test "sensitive guard: .env.example (allowlist) is still exempt after normalization (exit 0)" {
  make_repo
  in_repo "touch -- '.env.example'"
  run_hook --scan-only
  [ "$status" -eq 0 ]
}

# ============================================================
# R42-①b: normalize-then-exact-set classifier redesign
# (_normalize_basename / _is_sensitive_path) — full bypass-class matrix.
#
# The recurring bypass class (C-quoted paths -> leading-dash basenames ->
# embedded-newline paths -> trailing-whitespace/dot decoration) is closed
# by construction: every classification now goes through one normalizer
# before any exact/prefix/extension decision is made, so there is no raw
# anchor left for a new decoration to shift. These cases enumerate the
# whole known class plus a control set of non-sensitive names to prove the
# guard neither over- nor under-fires after the redesign.
# ============================================================

@test "class matrix: bare server.pem trips (exit 3)" {
  make_repo
  in_repo "touch -- 'server.pem'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"server.pem"* ]]
}

@test "class matrix: bare id.key trips (exit 3)" {
  make_repo
  in_repo "touch -- 'id.key'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"id.key"* ]]
}

@test "class matrix: bare credentials.json trips (exit 3)" {
  make_repo
  in_repo "touch -- 'credentials.json'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"credentials.json"* ]]
}

@test "class matrix: bare id_rsa trips (exit 3)" {
  make_repo
  in_repo "touch -- 'id_rsa'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"id_rsa"* ]]
}

@test "class matrix: bare .env trips (exit 3)" {
  make_repo
  in_repo "touch -- '.env'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *".env"* ]]
}

@test "class matrix: bare .env.local trips (exit 3)" {
  make_repo
  in_repo "touch -- '.env.local'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *".env.local"* ]]
}

@test "class matrix: case variant Server.PEM trips (exit 3)" {
  make_repo
  in_repo "touch -- 'Server.PEM'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"Server.PEM"* ]]
}

@test "class matrix: case variant ID_RSA trips (exit 3)" {
  make_repo
  in_repo "touch -- 'ID_RSA'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"ID_RSA"* ]]
}

@test "class matrix: case variant Credentials.JSON trips (exit 3)" {
  make_repo
  in_repo "touch -- 'Credentials.JSON'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"Credentials.JSON"* ]]
}

@test "class matrix: leading-dash -id_rsa.pem trips (exit 3)" {
  make_repo
  in_repo "touch -- '-id_rsa.pem'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"id_rsa.pem"* ]]
}

@test "class matrix: embedded newline safe<NL>id_rsa trips (exit 3)" {
  make_repo
  local newline_name
  newline_name=$(printf 'safe\nid_rsa')
  touch "$REPO/$newline_name" || skip "filesystem/git rejected an embedded-newline filename"

  run_in_repo "git status --porcelain -z | tr '\\0' '|' | grep -q 'id_rsa'"
  [ "$status" -eq 0 ] || skip "git did not report the embedded-newline path as expected"

  run_hook --scan-only
  [ "$status" -eq 3 ]
}

@test "class matrix: trailing space 'server.pem ' trips (exit 3)" {
  make_repo
  in_repo "touch -- 'server.pem '"
  run_hook --scan-only
  [ "$status" -eq 3 ]
}

@test "class matrix: trailing dot 'credentials.json.' trips (exit 3)" {
  make_repo
  in_repo "touch -- 'credentials.json.'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
}

@test "class matrix: trailing dots+spaces 'id.key.  ' trips (exit 3)" {
  make_repo
  in_repo "touch -- 'id.key.  '"
  run_hook --scan-only
  [ "$status" -eq 3 ]
}

# Double-extension decision: a name is classified by its LAST '.'-delimited
# extension only. `secret.pem.txt`'s real extension is `txt`, so this is
# NOT sensitive — a documented, deliberate choice (see the comment in
# _is_sensitive_path): treating "pem/key as any extension segment" would
# make ordinary multi-dot names (`pem.txt.old`, dated backup naming) an
# unbounded false-positive surface, for a bypass that already leaves a
# very recognizable rename trail for the human who disposes of guard hits.
@test "class matrix: double-extension secret.pem.txt does NOT trip (exit 0, real ext is txt)" {
  make_repo
  in_repo "touch -- 'secret.pem.txt'"
  run_hook --scan-only
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "class matrix: allowlist precision — .env.example exempt (exit 0)" {
  make_repo
  in_repo "touch -- '.env.example'"
  run_hook --scan-only
  [ "$status" -eq 0 ]
}

@test "class matrix: allowlist precision — .env.example.bak trips (exit 3)" {
  make_repo
  in_repo "touch -- '.env.example.bak'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
}

@test "class matrix: allowlist precision — .env.examplex trips (exit 3)" {
  make_repo
  in_repo "touch -- '.env.examplex'"
  run_hook --scan-only
  [ "$status" -eq 3 ]
}

@test "class matrix: allowlist precision — '.env.example ' (trailing space) stays exempt (exit 0)" {
  make_repo
  in_repo "touch -- '.env.example '"
  run_hook --scan-only
  [ "$status" -eq 0 ]
}

@test "class matrix control: README.md does not trip (exit 0)" {
  make_repo
  in_repo "touch -- 'README.md'"
  run_hook --scan-only
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "class matrix control: src.js does not trip (exit 0)" {
  make_repo
  in_repo "touch -- 'src.js'"
  run_hook --scan-only
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "class matrix control: main.go does not trip (exit 0)" {
  make_repo
  in_repo "touch -- 'main.go'"
  run_hook --scan-only
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "class matrix control: package.json does not trip (exit 0)" {
  make_repo
  in_repo "touch -- 'package.json'"
  run_hook --scan-only
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "class matrix control: notes.txt does not trip (exit 0)" {
  make_repo
  in_repo "touch -- 'notes.txt'"
  run_hook --scan-only
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "SEC-R4-NEW-1: committed secret + unresolvable --base fails CLOSED (exit 2, not 0)" {
  make_repo
  make_work_branch "improve/2026-07-14-badbase"
  in_repo "printf 'KEY\n' > server.pem && git add -A && git commit -q -m 'committed secret'"

  # working tree clean — the only way to catch the secret is the committed scan
  run_in_repo "git status --porcelain"
  [ -z "$output" ]

  # A bad base ref must NOT read as clean (exit 0) — that would let the
  # committed secret past the push-time gate. Fail closed: exit 2 run-error.
  run_hook --scan-only --base no_such_ref_xyz
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"does not resolve"* ]]

  # And a VALID base still catches it (guards against a fix that fails closed
  # on everything).
  run_hook --scan-only --base trunk
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"server.pem"* ]]
}

# ============================================================
# SEC-R5: range-scan redesign (<base>..<head> two-dot, per-commit
# introductions) — closes SEC-R5-CRIT-1 (scan targeted ambient HEAD, not the
# work branch actually being pushed) and SEC-R5-CRIT-2 (three-dot net-diff
# missed a secret added then deleted within the same work branch).
# ============================================================

@test "SEC-R5-CRIT-1: HEAD moved to base branch after a committed secret on work; --base --head still catches it (exit 3, names .env)" {
  # RED-proof scenario: commit .env on the work branch, then move HEAD to
  # trunk (simulating a post-gate verify command, Step 5, switching
  # branches mid-run). `git push ... <work-branch>` would still ship the
  # secret regardless of where HEAD currently sits. Scanning must target
  # the work branch explicitly via --head, never the ambient HEAD.
  make_repo
  make_work_branch "improve/2026-07-14-head-moved"
  in_repo "printf 'SECRET=x\n' > .env && git add -A && git commit -q -m 'oops committed secret'"
  in_repo "git checkout -q trunk"

  run_in_repo "git branch --show-current"
  [ "$output" = "trunk" ]

  run_hook --scan-only --base trunk --head improve/2026-07-14-head-moved
  [ "$status" -eq 3 ]
  [[ "$stderr" == *".env"* ]]

  # Repo untouched: still on trunk (the hook must not switch branches).
  run_in_repo "git branch --show-current"
  [ "$output" = "trunk" ]
}

@test "SEC-R5: bad --head ref fails CLOSED (exit 2, not 0)" {
  make_repo
  make_work_branch "improve/2026-07-14-badhead"
  in_repo "printf 'KEY\n' > server.pem && git add -A && git commit -q -m 'committed secret'"

  run_hook --scan-only --base trunk --head no_such_head_ref_xyz
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"does not resolve"* ]]
}

@test "SEC-R5: add-then-modify within range is flagged (both the introducing and the modifying commit report the hit)" {
  # Per-commit range scanning legitimately reports the path once per commit
  # that introduces/touches it (commit 1 adds .env, commit 2 modifies it) —
  # this is a duplicate-hit, not a bypass or a false negative, and is
  # distinct from the SEC-F-class dedup guarantees (which are about a
  # single porcelain/diff-tree record, not about collapsing hits across
  # separate commits). The load-bearing assertion is simply that the exit
  # code and path are correct; a caller that wants a deduplicated path list
  # can post-process the (sorted, small) hit output.
  make_repo
  make_work_branch "improve/2026-07-14-add-then-modify"
  in_repo "printf 'SECRET=x\n' > .env && git add -A && git commit -q -m 'add secret'"
  in_repo "printf 'SECRET=y\n' > .env && git add -A && git commit -q -m 'modify secret'"

  run_hook --scan-only --base trunk --head improve/2026-07-14-add-then-modify
  [ "$status" -eq 3 ]
  [[ "$stderr" == *".env"* ]]
}

@test "SEC-R5: a file present in base and never touched by the work branch is not in the range diff at all (exit 0)" {
  make_repo
  in_repo "printf 'SECRET=x\n' > .env && git add -A && git commit -q -m 'secret already in base, never touched'"
  make_work_branch "improve/2026-07-14-untouched"
  in_repo "echo change >> src/main.txt && git add -A && git commit -q -m 'unrelated change'"

  run_hook --scan-only --base trunk --head improve/2026-07-14-untouched
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "SEC-R5: rename-introduced-then-deleted within range is flagged (introduction survives a later deletion)" {
  make_repo
  make_work_branch "improve/2026-07-14-rename-then-delete"
  in_repo "git mv src/main.txt server.pem && git commit -q -m 'rename to pem'"
  in_repo "git rm -q server.pem && git commit -q -m 'remove the pem'"

  run_hook --scan-only --base trunk --head improve/2026-07-14-rename-then-delete
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"server.pem"* ]]
}

@test "SEC-R5: working-tree hit is still caught with the new --base/--head signature" {
  make_repo
  make_work_branch "improve/2026-07-14-worktree-still-works"
  in_repo "printf 'SECRET=x\n' > .env"

  run_hook --scan-only --base trunk --head improve/2026-07-14-worktree-still-works
  [ "$status" -eq 3 ]
  [[ "$stderr" == *".env"* ]]
}

@test "SEC-R6-CRIT-1: a secret introduced by a MERGE commit's own tree (in neither parent) IS flagged" {
  make_repo
  # A merge whose conflict-resolution tree adds .env — present in the merge
  # result but in NEITHER parent, so no single-parent commit in the range
  # carries it. diff-tree without -m emits nothing for a merge commit (exit 0,
  # silent) → the pre-fix scan read clean while `git push` would still ship it.
  make_work_branch "improve/2026-07-14-merge"
  in_repo "echo w > wf && git add wf && git commit -q -m wc"
  in_repo "git checkout -q -b sidebr trunk && echo s > sf && git add sf && git commit -q -m sc"
  in_repo "git checkout -q improve/2026-07-14-merge"
  in_repo "git merge -q --no-commit --no-ff sidebr || true"
  in_repo "printf 'SECRET=y\n' > .env && git add .env && git commit -q -m 'merge + resolve introduces .env'"

  # Prove the merge really is a merge and the secret is in neither parent.
  run_in_repo "git rev-list --parents -n1 improve/2026-07-14-merge | wc -w"
  [ "$output" -eq 3 ]

  run_hook --scan-only --base trunk --head improve/2026-07-14-merge
  [ "$status" -eq 3 ]
  [[ "$stderr" == *".env"* ]]
}

@test "SEC-R6: a clean merge (no secret introduced) is not flagged" {
  make_repo
  make_work_branch "improve/2026-07-14-cleanmerge"
  in_repo "echo w > wf && git add wf && git commit -q -m wc"
  in_repo "git checkout -q -b sidebr2 trunk && echo s > sf && git add sf && git commit -q -m sc"
  in_repo "git checkout -q improve/2026-07-14-cleanmerge"
  in_repo "git merge -q --no-ff sidebr2 || true"

  run_hook --scan-only --base trunk --head improve/2026-07-14-cleanmerge
  [ "$status" -eq 0 ]
}

@test "SEC-R7: a base symlink at a sensitive name, replaced by a real key file (type change T), IS flagged" {
  make_repo
  # base carries `server.pem` as an innocuous symlink; the work branch replaces
  # it with a real file holding key material. git reports this as `T server.pem`
  # (type change), which --diff-filter=AMRC (no T) silently dropped — the
  # secret-shaped blob would then ship. Must be caught.
  in_repo "ln -s /dev/null server.pem && git add server.pem && git commit -q -m 'base: pem as symlink'"
  make_work_branch "improve/2026-07-14-typechange"
  in_repo "rm server.pem && printf 'PRIVATE KEY\n' > server.pem && git add server.pem && git commit -q -m 'replace symlink with real key file'"

  run_hook --scan-only --base trunk --head improve/2026-07-14-typechange
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"server.pem"* ]]
}

@test "SEC-R7: an innocuous-named type change is not flagged" {
  make_repo
  in_repo "ln -s /dev/null notes.txt && git add notes.txt && git commit -q -m 'base symlink'"
  make_work_branch "improve/2026-07-14-tc-innocuous"
  in_repo "rm notes.txt && printf 'x\n' > notes.txt && git add notes.txt && git commit -q -m 'realize file'"

  run_hook --scan-only --base trunk --head improve/2026-07-14-tc-innocuous
  [ "$status" -eq 0 ]
}
