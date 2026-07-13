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
#   improve-rollback.sh --scan-only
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
#   --scan-only       runs ONLY the sensitive-file scan (below) against the
#                      CURRENT repo's porcelain state — no --orig/--work
#                      required, nothing else in this file executes. Same
#                      output contract as the guard inside rollback: exit 0
#                      and silent on a clean scan, exit 3 with the offending
#                      paths (one per line) on stderr on a hit. Intended for
#                      pipeline.md Step 4 to gate BEFORE any branch work
#                      starts, reusing this file as the single scan
#                      implementation (never duplicated).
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
# Sensitive-file guard (SEC-R2-F2, hardened by SEC-R3-CRIT-1), checked
# BEFORE any WIP-commit: new/modified/renamed paths from
# `git status --porcelain -z` (NUL-separated — never the quoted, line-based
# form, which mis-parses paths containing a backslash/quote/control byte)
# are scanned (case-insensitive basename match) against: .env* (except
# .env.example), *.pem, *.key, id_rsa*, credentials.json. Any hit aborts
# with the offending PATHS ONLY (never file contents) printed to stderr,
# exit 3, nothing committed, no branch switch. This is the documented C8
# acceptance exception: after an abort here the repo is deliberately left
# dirty on the work branch. (SEC-R3-MINOR-1: the old ' -> ' substring
# heuristic for renames is gone — renames are now detected from the
# porcelain status letter and their old-path record is scanned directly.)
# (SEC-F1: basename is called with `--` so a leading-dash basename is never
# misread as an option. SEC-F2: a path containing a raw embedded newline —
# legal under -z, unescaped by git — fails closed as sensitive regardless of
# basename match, since no legitimate cleanup candidate has one.)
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
#   guard abort (nothing committed, no branch switch, tree left dirty for
#   the main rollback path; repo untouched for --scan-only).
# Diagnostics always go to stderr.

set -u

usage() {
  cat >&2 <<'EOF'
Usage: improve-rollback.sh --orig <branch> --work <branch> [--base <branch>] [--record <file>]
       improve-rollback.sh --scan-only
Exit: 0 ok / 2 refusal (nothing touched) / 3 sensitive-file guard abort (tree left dirty)
EOF
}

# Sensitive-file basename patterns (case-insensitive), mirroring the plan's
# list verbatim: .env* except .env.example, *.pem, *.key, id_rsa*,
# credentials.json.
_is_sensitive_path() {
  local base
  # `--` stops option parsing: a basename that itself starts with '-'
  # (e.g. a root-relative "-id_rsa.pem") would otherwise be misread by GNU
  # basename as an option, leaving $base empty and silently bypassing every
  # case pattern below (SEC-F1).
  base=$(basename -- "$1")
  local lower
  lower=$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')

  # Strip trailing whitespace and dots before matching (SEC — suffix/exact-
  # anchored patterns below only fire on the exact tail, so `server.pem `
  # (trailing space) or `credentials.json.` would otherwise slip past a
  # `*.pem` / `credentials.json` match. A trailing-dot/space filename is
  # already a red flag on its own; normalizing here fails safe rather than
  # letting the decoration defeat the anchor). The allowlist exemption is
  # evaluated against the normalized form too, so `.env.example ` is NOT a
  # way to smuggle an allow.
  lower="${lower%"${lower##*[![:space:].]}"}"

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

# A raw newline byte embedded in a path (legal on Linux filesystems) is NOT
# escaped by `git status --porcelain -z` — only the NUL record terminator
# delimits entries. The basename-glob match in _is_sensitive_path is anchored
# to the whole string, so a crafted path like "safe.txt<NL>id_rsa" starts
# with "safe.txt" and matches no pattern, silently bypassing the guard
# (SEC-F2). No legitimate cleanup candidate has a newline in its name, so
# the safe default is to fail closed: flag any such path as sensitive
# without attempting to parse it further.
_has_embedded_newline() {
  case "$1" in
    *$'\n'*) return 0 ;;
  esac
  return 1
}

# Scans `git status --porcelain -z` new/modified paths for sensitive-file
# hits. Prints matching paths (one per line) on stdout; returns 1 if any
# were found, 0 otherwise. Must be called with CWD inside the repo.
#
# Uses the NUL-separated (-z) porcelain form so paths are never C-quoted
# (git's normal --porcelain quotes any path containing a backslash, quote,
# or control byte, which previously broke the line-based basename/suffix
# match — SEC-R3-CRIT-1). Each record is "XY PATH\0"; a rename/copy
# (X or Y == 'R'/'C') is followed by a SEPARATE NUL-terminated record
# holding the OLD path with no status prefix. This scan reads that old-path
# record too (rather than skipping it) and checks it as well — scanning
# BOTH old and new paths is simpler than tracking rename state across
# iterations and is still conservative (a false positive here only means a
# harmless extra abort, never a bypass).
_scan_sensitive() {
  local hits="" record status_code path
  while IFS= read -r -d '' record; do
    [ -n "$record" ] || continue
    status_code="${record:0:2}"
    path="${record:3}"
    if _has_embedded_newline "$path" || _is_sensitive_path "$path"; then
      hits="${hits}${path}"$'\n'
    fi
    case "$status_code" in
      R*|*R|C*|*C)
        # Old-path record: no status prefix, just the bare path.
        if IFS= read -r -d '' path; then
          if _has_embedded_newline "$path" || _is_sensitive_path "$path"; then
            hits="${hits}${path}"$'\n'
          fi
        fi
        ;;
    esac
  done < <(git status --porcelain -z 2>/dev/null)

  [ -z "$hits" ] && return 0
  printf '%s' "$hits"
  return 1
}

# --scan-only: run ONLY the sensitive-file scan against the current repo's
# porcelain state. No --orig/--work required. Same output contract as the
# guard inside cmd_rollback: silent + exit 0 on a clean scan; offending
# paths (one per line) on stderr + exit 3 on a hit. Repo is never touched.
cmd_scan_only() {
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
    echo "improve-rollback: not inside a git work tree" >&2
    return 2
  }

  local sensitive_hits
  if ! sensitive_hits=$(_scan_sensitive); then
    echo "improve-rollback: sensitive-shaped file(s) found in the work tree:" >&2
    printf '%s\n' "$sensitive_hits" | while IFS= read -r p; do
      [ -n "$p" ] && echo "  $p" >&2
    done
    return 3
  fi

  return 0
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

if [ "${1:-}" = "--scan-only" ]; then
  shift
  if [ $# -gt 0 ]; then
    echo "improve-rollback: --scan-only takes no further arguments" >&2
    exit 2
  fi
  cmd_scan_only
  exit $?
fi

cmd_rollback "$@"
exit $?
