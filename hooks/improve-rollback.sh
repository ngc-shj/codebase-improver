#!/bin/bash
# Rollback primitive for the codebase-improver skill (C8/F9).
#
# On any gate failure at pipeline Steps 4-7, this hook restores the target
# repo exactly: WIP-commit any uncommitted changes onto the work branch
# (restoration never needs `git reset --hard` / `git clean` / stash),
# checkout the original branch, and delete the work branch. It is the ONLY
# place those three mutating git operations are chained for rollback.
#
# Usage:
#   improve-rollback.sh --orig <branch> --work <branch> [--base <branch>]
#                        [--record <file>]
#
#   --orig <branch>   branch to restore (ORIG_BRANCH, recorded at Step 0)
#   --work <branch>   work branch to WIP-commit-and-delete
#   --base <branch>   optional; the resolved base branch, checked only for
#                      the work==base refusal case
#   --record <file>   optional; path to a run-state file the caller writes
#                      at branch-creation time (Step 3), containing exactly
#                      two lines:
#                        work=<branch-name>
#                        created_from=<sha>
#                      This is the mechanical realization of the plan's
#                      "<work-branch> is the literal name recorded at step 3
#                      in the run tmpdir, never guessed by pattern" — when
#                      given, rollback refuses unless the file is readable
#                      and its work= line matches --work exactly. Omitting
#                      --record skips this specific confirmation (the
#                      caller may still be trusted to pass the correct
#                      --work value; the other refusal cases still apply).
#
# Refusal cases (checked FIRST, in this order; each exits nonzero WITHOUT
# deleting/committing/switching anything; message to stderr):
#   1. --work equals --orig                        -> exit 2
#   2. --work equals --base (when --base supplied)  -> exit 2
#   3. --orig branch does not exist                 -> exit 2
#   4. --work branch does not exist                 -> exit 2
#   5. --record given but missing/unreadable, or its work= line does not
#      match --work                                 -> exit 2
#
# Sensitive-file guard (SEC-R2-F2), checked BEFORE any WIP-commit: new or
# modified paths in `git status --porcelain` are scanned (case-insensitive
# basename match) against: .env* (except .env.example), *.pem, *.key,
# id_rsa*, credentials.json. Any hit aborts with the offending PATHS ONLY
# (never file contents) printed to stderr, exit 3, nothing committed, no
# branch switch. This is the documented C8 acceptance exception: after an
# abort here the repo is deliberately left dirty on the work branch.
#
# Main path: if the work branch's tree is dirty, `git add -A && git commit`
# a WIP commit on the work branch; then `git checkout <orig>`; then
# `git branch -D <work>`. Exit 0. Post-state: porcelain empty, current
# branch == orig, work branch absent from `git branch --list`.
#
# No `git reset`, `git clean`, or stash anywhere in this file (forbidden
# patterns, repo-wide).
#
# Exit codes: 0 success / 2 refusal (nothing touched) / 3 sensitive-file
#   guard abort (nothing committed, no branch switch, tree left dirty).
# Diagnostics always go to stderr.

set -u

usage() {
  cat >&2 <<'EOF'
Usage: improve-rollback.sh --orig <branch> --work <branch> [--base <branch>] [--record <file>]
Exit: 0 ok / 2 refusal (nothing touched) / 3 sensitive-file guard abort (tree left dirty)
EOF
}

# Sensitive-file basename patterns (case-insensitive), mirroring the plan's
# list verbatim: .env* except .env.example, *.pem, *.key, id_rsa*,
# credentials.json.
_is_sensitive_path() {
  local base
  base=$(basename "$1")
  local lower
  lower=$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')

  case "$lower" in
    .env.example) return 1 ;;
    .env*) return 0 ;;
    *.pem) return 0 ;;
    *.key) return 0 ;;
    id_rsa*) return 0 ;;
    credentials.json) return 0 ;;
  esac
  return 1
}

# Scans `git status --porcelain` new/modified paths for sensitive-file
# hits. Prints matching paths (one per line) on stdout; returns 1 if any
# were found, 0 otherwise. Must be called with CWD inside the repo.
_scan_sensitive() {
  local hits="" line path status_code
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    status_code="${line:0:2}"
    path="${line:3}"
    # Renames report as "old -> new"; the new path is what now exists.
    case "$path" in
      *' -> '*) path="${path#* -> }" ;;
    esac
    if _is_sensitive_path "$path"; then
      hits="${hits}${path}"$'\n'
    fi
  done < <(git status --porcelain 2>/dev/null)

  [ -z "$hits" ] && return 0
  printf '%s' "$hits"
  return 1
}

cmd_rollback() {
  local orig="" work="" base="" record=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --orig)
        [ $# -ge 2 ] || { echo "improve-rollback: --orig needs a branch name" >&2; return 2; }
        orig="$2"; shift 2 ;;
      --work)
        [ $# -ge 2 ] || { echo "improve-rollback: --work needs a branch name" >&2; return 2; }
        work="$2"; shift 2 ;;
      --base)
        [ $# -ge 2 ] || { echo "improve-rollback: --base needs a branch name" >&2; return 2; }
        base="$2"; shift 2 ;;
      --record)
        [ $# -ge 2 ] || { echo "improve-rollback: --record needs a file path" >&2; return 2; }
        record="$2"; shift 2 ;;
      *) echo "improve-rollback: unknown argument: $1" >&2; return 2 ;;
    esac
  done

  [ -n "$orig" ] || { echo "improve-rollback: --orig is required" >&2; return 2; }
  [ -n "$work" ] || { echo "improve-rollback: --work is required" >&2; return 2; }

  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
    echo "improve-rollback: not inside a git work tree" >&2
    return 2
  }

  # --- Refusal cases FIRST, in plan order -----------------------------
  if [ "$work" = "$orig" ]; then
    echo "improve-rollback: refusing — --work equals --orig ($work)" >&2
    return 2
  fi

  if [ -n "$base" ] && [ "$work" = "$base" ]; then
    echo "improve-rollback: refusing — --work equals --base ($work)" >&2
    return 2
  fi

  if ! git show-ref --verify --quiet "refs/heads/$orig"; then
    echo "improve-rollback: refusing — --orig branch does not exist: $orig" >&2
    return 2
  fi

  if ! git show-ref --verify --quiet "refs/heads/$work"; then
    echo "improve-rollback: refusing — --work branch does not exist: $work" >&2
    return 2
  fi

  if [ -n "$record" ]; then
    if [ ! -r "$record" ]; then
      echo "improve-rollback: refusing — --record file missing or unreadable: $record" >&2
      return 2
    fi
    local recorded_work
    recorded_work=$(sed -n 's/^work=//p' "$record" | head -n1)
    if [ "$recorded_work" != "$work" ]; then
      echo "improve-rollback: refusing — --record file does not confirm --work ($work); recorded work=${recorded_work:-<none>}" >&2
      return 2
    fi
  fi

  # --- Sensitive-file guard, BEFORE any WIP-commit ---------------------
  local sensitive_hits
  if ! sensitive_hits=$(_scan_sensitive); then
    echo "improve-rollback: refusing to commit — sensitive-shaped file(s) in the work tree; dispose of these manually, then retry:" >&2
    printf '%s\n' "$sensitive_hits" | while IFS= read -r p; do
      [ -n "$p" ] && echo "  $p" >&2
    done
    return 3
  fi

  # --- Main path: WIP-commit if dirty, checkout orig, delete work ------
  local porcelain
  porcelain=$(git status --porcelain 2>/dev/null)
  if [ -n "$porcelain" ]; then
    git add -A || { echo "improve-rollback: git add -A failed" >&2; return 1; }
    git commit -q -m "wip: discarded by improve-rollback" || {
      echo "improve-rollback: WIP commit failed" >&2
      return 1
    }
  fi

  git checkout -q "$orig" || {
    echo "improve-rollback: git checkout $orig failed" >&2
    return 1
  }

  git branch -q -D "$work" || {
    echo "improve-rollback: git branch -D $work failed" >&2
    return 1
  }

  return 0
}

cmd_rollback "$@"
exit $?
