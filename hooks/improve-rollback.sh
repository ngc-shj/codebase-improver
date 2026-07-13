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
#   improve-rollback.sh --orig <branch> --work <branch> --record <file>
#                        [--base <branch>]
#   improve-rollback.sh --scan-only [--base <ref>]
#
#   --orig <branch>   branch to restore (ORIG_BRANCH, recorded at Step 0)
#   --work <branch>   work branch to WIP-commit-and-delete
#   --base <branch>   optional; the resolved base branch, checked only for
#                      the work==base refusal case
#   --record <file>   MANDATORY for rollback (cmd_rollback; --scan-only does
#                      not use it at all). Path to a run-state file the
#                      caller writes at branch-creation time (Step 3),
#                      containing exactly two lines:
#                        work=<branch-name>
#                        created_from=<sha>
#                      This is the mechanical realization of the plan's
#                      "<work-branch> is the literal name recorded at step 3
#                      in the run tmpdir, never guessed by pattern" — rollback
#                      refuses unless the file is readable, its work= line
#                      matches --work exactly, AND --work's current HEAD
#                      descends from created_from (SEC-R4-CRIT-1: without
#                      this a WIP-commit could land on a rewritten/foreign
#                      history that merely happens to share the branch name).
#   --scan-only       runs the sensitive-file scan against the CURRENT
#                      repo's working-tree porcelain state — no --orig/--work
#                      required, nothing else in this file executes. Same
#                      output contract as the guard inside rollback: exit 0
#                      and silent on a clean scan, exit 3 with the offending
#                      paths (one per line) on stderr on a hit. Intended for
#                      pipeline.md Step 4 to gate BEFORE any branch work
#                      starts, reusing this file as the single scan
#                      implementation (never duplicated).
#   --scan-only --base <ref> [--head <ref>]   ALSO scans the COMMITTED
#                      history RANGE `<base>..<head>` (TWO-dot, never
#                      three-dot) for sensitive paths INTRODUCED anywhere in
#                      that range (SEC-R4-MAJOR-1, redesigned per
#                      SEC-R5-CRIT-1/2 below). `--head` defaults to `HEAD`
#                      only when omitted, for backward-compat callers that
#                      truly mean "whatever branch is currently checked
#                      out"; pipeline.md Step 7 MUST pass
#                      `--head <work-branch>` explicitly at push time —
#                      relying on the HEAD default there would silently
#                      re-open SEC-R5-CRIT-1 (below) the moment anything
#                      moves HEAD off the work branch. A hit in EITHER the
#                      working tree or the committed range -> exit 3.
#                      Without --base, --scan-only stays working-tree-only
#                      (backward compatible).
#
#   Two bugs in the prior `<base>...HEAD` (three-dot) design, both
#   redesigned here (SEC-R5):
#
#   SEC-R5-CRIT-1 (wrong ref entirely): the scan used the ambient `HEAD`,
#   but `git push <remote> <work-branch>` sends `<work-branch>`, not
#   whatever HEAD happens to be. A post-gate verify command (Step 5) runs
#   arbitrary repo shell and can move HEAD to another branch (e.g. back to
#   the base); a scan keyed on HEAD then diffs the WRONG ref pair and reads
#   clean while the actual work branch still carries a committed secret that
#   `git push ... <work-branch>` will ship. Fix: `--head` names the ref to
#   scan explicitly — never inferred from ambient HEAD when the caller means
#   the work branch.
#
#   SEC-R5-CRIT-2 (wrong diff shape): `<base>...HEAD` (three-dot) is the NET
#   tree diff between the merge-base and the tip — it shows only what
#   differs in the FINAL state. A secret ADDED in one commit and DELETED in
#   a later commit, both within the same work branch, nets to "no
#   difference" and is invisible to a three-dot diff, even though the
#   secret's blob is fully committed and reachable in `git log -p
#   <base>..<head>`, and `git push` ships that history. Fix: enumerate every
#   commit in the TWO-dot range `<base>..<head>` and inspect what EACH ONE
#   introduces, so an introduction is caught even if a later commit in the
#   same range deletes it.
#
#   The load-bearing distinction (see _scan_sensitive_committed below): a
#   file present in <base> and merely deleted by the work branch is NOT a
#   hit (the work branch introduced nothing — appears only as D in the
#   range, and D is never flagged). A file NOT in <base> that the work
#   branch adds, modifies-into-existence, or renames/copies to a sensitive
#   name IS a hit, in ANY commit in the range, even if a still-later commit
#   in that same range deletes it again.
#
# Refusal cases for cmd_rollback (checked FIRST, in this order; each exits
# nonzero WITHOUT deleting/committing/switching anything; message to stderr):
#   1. --work equals --orig                        -> exit 2
#   2. --work equals --base (when --base supplied)  -> exit 2
#   3. --orig branch does not exist                 -> exit 2
#   4. --work branch does not exist                 -> exit 2
#   5. --record missing (no longer optional)        -> exit 2
#   6. --record file unreadable, or its work= line does not match --work,
#      or its created_from= line is missing/malformed, or --work's HEAD
#      does not descend from created_from            -> exit 2
#   7. HEAD is not currently on --work (detached, or on any other branch,
#      including a branch switch caused mid-run by an arbitrary repo verify
#      command) -> exit 2. This is the core SEC-R4-CRIT-1 fix: the
#      WIP-commit below must never be able to land anywhere but the work
#      branch, and checking existence of --orig/--work is not sufficient —
#      HEAD itself must be confirmed on --work immediately before the first
#      mutating git op.
# The HEAD==work check is ordered LAST among refusals (after the
# --record/created_from checks) so that a record mismatch is reported with
# its own specific message even when HEAD has also drifted; both are cheap,
# read-only checks and their relative order does not change what gets
# mutated (nothing, in either order).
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
# R42-①b root-cause fix: classification is normalize-then-exact-set, not a
# glob `case` on the raw basename (see _normalize_basename/_is_sensitive_path
# below). Every prior round patched one decoration at a time (C-quoted paths,
# leading-dash basenames, embedded newlines, trailing whitespace/dots)
# because the underlying glob match stayed anchored to whatever raw string
# reached it; this redesign gives the whole decoration class exactly one
# normalization chokepoint feeding exact/prefix/extension-structured checks,
# so there is no raw anchor left for a future decoration to shift.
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
Usage: improve-rollback.sh --orig <branch> --work <branch> --record <file> [--base <branch>]
       improve-rollback.sh --scan-only [--base <ref> [--head <ref>]]

--scan-only --base <ref> scans the committed history RANGE <base>..<head>
(two-dot) for sensitive paths INTRODUCED anywhere in that range, even if a
later commit in the same range deletes them. --head defaults to HEAD only
when omitted; the pipeline passes --head <work-branch> explicitly at push
time so the scan always targets the branch being pushed, never whatever
HEAD happens to be.

Exit: 0 ok / 2 refusal or run-error (nothing touched) / 3 sensitive-file guard abort (tree left dirty)
EOF
}

# Sentinel returned by _normalize_basename when the input path contains a
# raw embedded newline. It cannot collide with any real normalized basename
# because a real basename can never contain a newline byte (basename never
# emits one) or match this exact literal, so downstream `case` matching in
# _is_sensitive_path is guaranteed to fall through every branch except the
# one that exists to catch it.
_NEWLINE_SENTINEL='<embedded-newline-sentinel>'

# Single normalization chokepoint (root-cause fix for the recurring bypass
# class: C-quoted paths -> leading-dash basenames -> embedded-newline paths
# -> trailing-whitespace/dot decoration). Every prior fix patched one
# decoration at a time because classification itself read the raw,
# undecorated basename; any new way to shift what the anchor sees kept
# reopening the bypass. Routing ALL classification through one normalizer
# means _is_sensitive_path never again sees raw, decorated input — there is
# no second path into the case logic for a future decoration to exploit.
_normalize_basename() {
  local base
  # `--` stops option parsing: a basename that itself starts with '-'
  # (e.g. a root-relative "-id_rsa.pem") would otherwise be misread by GNU
  # basename as an option, leaving $base empty and silently bypassing
  # classification (SEC-F1).
  base=$(basename -- "$1")

  # A raw newline byte embedded in a path (legal on Linux filesystems, legal
  # under `git status --porcelain -z`, never escaped by git) shifts the
  # anchor: a crafted "safe.txt<NL>id_rsa" starts with "safe.txt", which
  # matches nothing (SEC-F2). Fail closed via a sentinel that every
  # classification branch treats as sensitive, rather than trying to parse
  # or strip the newline.
  case "$base" in
    *$'\n'*) printf '%s' "$_NEWLINE_SENTINEL"; return ;;
  esac

  local lower
  lower=$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')

  # Strip a trailing run of whitespace AND dots. Every anchored check below
  # (exact match, prefix, extension) reads the tail or head of this
  # normalized string, so `server.pem `, `credentials.json.`, and
  # `id.key.  ` all collapse to their undecorated form before any decision
  # is made — decoration cannot shift what the anchor sees because there is
  # only one anchor left, and it runs after stripping.
  lower="${lower%"${lower##*[![:space:].]}"}"

  printf '%s' "$lower"
}

# Sensitive-file classifier (case-insensitive), mirroring the plan's list
# verbatim: .env* except exactly .env.example, *.pem, *.key, id_rsa*,
# credentials.json. Structured as normalize-then-exact-set rather than a
# glob `case` on the raw basename: every branch below decides on the fully
# normalized name via an explicit match mode (exact / prefix / extension),
# so there is no raw anchor left for a future decoration to shift.
_is_sensitive_path() {
  local normalized
  normalized=$(_normalize_basename "$1")

  # Fail-closed: an embedded-newline path never reaches the checks below —
  # it is unconditionally sensitive regardless of what precedes/follows the
  # newline in the raw path (SEC-F2, preserved from the prior fix).
  [ "$normalized" = "$_NEWLINE_SENTINEL" ] && return 0

  # Exact-match allowlist FIRST, evaluated against the normalized name so a
  # decorated ".env.example " or ".env.example." cannot smuggle an allow,
  # and so it takes precedence over the .env* prefix check below.
  [ "$normalized" = ".env.example" ] && return 1

  # Prefix families: `.env*` and `id_rsa*` are genuinely prefix-globs per
  # the C8 contract (any file whose name STARTS WITH these is in scope,
  # not just an exact name). Prefix matching is exact and unambiguous here
  # (no glob metacharacters involved) and is intentionally the ONE place
  # this classifier still uses prefix semantics — everything else below is
  # an exact set.
  case "$normalized" in
    .env*) return 0 ;;
    id_rsa*) return 0 ;;
  esac

  # Exact full-name set (not a suffix glob): normalization already
  # collapsed trailing whitespace/dots, so `credentials.json.` reaches
  # here as `credentials.json` and matches exactly.
  [ "$normalized" = "credentials.json" ] && return 0

  # Extension check: split off the LAST '.'-delimited segment of the
  # normalized name and test SET membership, rather than a `*.pem`/`*.key`
  # suffix glob. This closes the double-extension attack: a name is
  # decided by its real (final) extension, never by whether "pem"/"key"
  # appears anywhere earlier in the name.
  #
  # Deliberate choice on the double-extension question: `secret.pem.bak`
  # is treated as NOT sensitive (final extension is `bak`) — a `.bak` copy
  # of a pem is not itself a live key file read by any tool, mirroring the
  # existing `.env.example` allowlist precedent (an adjacent, textually
  # similar name is not automatically in scope). We do NOT extend this to
  # "pem/key as any extension segment" — that would make ordinary
  # non-secret names like `pem.txt.old` or a directory of dated backups
  # (`id.key.2024-01-01`) increasingly likely to false-positive as segment
  # counts grow, trading a bounded, already-mitigated risk (an attacker
  # renaming secret.pem -> secret.pem.bak still leaves a very recognizable
  # trail for a human reviewer disposing of guard hits, and the guard's
  # job is catching *live* secret files entering the object store, not
  # every possible historical rename) for an unbounded false-positive
  # surface on ordinary files. See "double-extension decision" below.
  local ext="${normalized##*.}"
  if [ "$ext" != "$normalized" ]; then
    case "$ext" in
      pem|key) return 0 ;;
    esac
  fi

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
    if _is_sensitive_path "$path"; then
      hits="${hits}${path}"$'\n'
    fi
    case "$status_code" in
      R*|*R|C*|*C)
        # Old-path record: no status prefix, just the bare path.
        if IFS= read -r -d '' path; then
          if _is_sensitive_path "$path"; then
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

# Scans the COMMITTED history RANGE `<base>..<head>` (TWO-dot — every commit
# reachable from <head> but not from <base>, i.e. exactly what
# `git push <remote> <head>` sends) for sensitive paths INTRODUCED by ANY
# commit in that range (SEC-R4-MAJOR-1, redesigned per SEC-R5-CRIT-1/2 — see
# the header comment for the full rationale). Reuses _is_sensitive_path (the
# SAME classifier _scan_sensitive uses) so classification logic is never
# duplicated. Prints matching paths (one per line) on stdout; returns 1 if
# any were found, 0 otherwise. Must be called with CWD inside the repo.
#
# Why per-commit introductions, not a single <base>...HEAD (three-dot) diff:
# a three-dot diff is the NET tree difference at the merge-base — a secret
# added in one commit and deleted by a later commit in the SAME range nets
# to nothing and would never appear, even though its blob is fully committed
# and pushed. Scanning each commit's OWN introduction catches it regardless
# of what a later commit in the range does.
#
# Mechanism: `git log --format=%H <base>..<head>` lists every commit in the
# range (oldest..newest is irrelevant — every commit is inspected
# independently); for each sha, `git diff-tree --no-commit-id --name-status
# -z -M -C -m --root --diff-filter=AMRCT -r <sha>` gives that COMMIT's own
# introductions only — added (A), modified (M), type-changed (T), rename-target
# (R, preceded by the NUL-terminated old path), copy-target (C, likewise) —
# with -M/-C enabling the same rename/copy detection `git diff` uses by default
# (verified: diff-tree does NOT detect renames without -M, unlike plain
# `git diff`). --diff-filter=AMRCT excludes ONLY deletions (D) from git's own
# output, so a commit that ONLY deletes a path (the base-preexisting-then-removed
# case) produces empty output for that commit and is correctly never a hit — the
# work branch introduced nothing there.
#
# SEC-R7 (type change): T MUST be in the filter. A base-preexisting sensitive
# NAME (e.g. `server.pem` as an innocuous symlink) replaced by the work branch
# with a real file carrying key material is reported by git as `T server.pem`,
# not A/M — so `--diff-filter=AMRC` (no T) dropped it and the secret-shaped
# blob shipped. T is an introduction of new content under a sensitive name and
# is classified through the same default (single-path-record) branch as A/M.
#
# SEC-R6-CRIT-1 (merge commits): `git diff-tree` on a MERGE commit produces
# NO output by default — it exits 0, silently, so a secret introduced by the
# merge's own conflict-resolution tree (present in the merge result but in
# NEITHER parent, hence reachable via no single-parent commit in the range)
# would sail through as "clean" while `git push` still ships it (verified via
# a real push+clone round trip). `-m` makes diff-tree emit one diff PER PARENT
# for merge commits, so a merge-introduced path appears as `A <path>` against
# every parent that lacks it — caught. `-m` does NOT change single-parent
# commit output (verified), and the per-parent duplication is harmless here
# because classification is "any hit -> flag", so a path reported N times
# still flags once. `--root` additionally surfaces the introductions of a
# parentless (root) commit should the range ever include one (e.g. an
# orphan-history work branch), which diff-tree otherwise emits as empty too.
#
# Records are "STATUS\0PATH\0" for A/M, and "R<score>\0OLDPATH\0NEWPATH\0" /
# "C<score>\0OLDPATH\0NEWPATH\0" for a rename/copy (TWO NUL-terminated paths
# follow the status). Only the NEW path is classified for R/C — the old path
# already existed before this commit (either in <base>, in which case it
# isn't an introduction, or introduced by an earlier commit in the range, in
# which case that earlier commit's own scan already caught it).
#
# Returns: 0 clean, 1 sensitive hits (printed), 2 the range could NOT be
# enumerated (unresolvable base/head ref, or a git failure mid-range). Fails
# CLOSED (SEC-R4-NEW-1 / R44): any git failure enumerating the range must
# NOT read as "clean", or a committed secret sails through the push-time
# gate. Mirrors cmd_surface_check's fail-closed posture on a bad range
# (improve-prescreen.sh).
_scan_sensitive_committed() {
  local base="$1" head="$2"
  # Validate both ends resolve as commits before enumerating — a bad ref
  # would otherwise make `git log`/`git diff-tree` exit nonzero (or silently
  # enumerate nothing), either of which must fail closed, not clean.
  git rev-parse --verify --quiet "${base}^{commit}" >/dev/null 2>&1 || {
    echo "improve-rollback: committed scan base ref does not resolve: $base" >&2
    return 2
  }
  git rev-parse --verify --quiet "${head}^{commit}" >/dev/null 2>&1 || {
    echo "improve-rollback: committed scan head ref does not resolve: $head" >&2
    return 2
  }

  # Write the commit list to a temp file (NUL-safe throughout: command
  # substitution would strip NULs from the per-commit diff-tree output
  # later, so the same discipline is used here for consistency and to
  # detect a `git log` failure via exit status, not empty stdout).
  local shalist_tmp
  shalist_tmp=$(mktemp "${TMPDIR:-/tmp}/improve-rb-range.XXXXXX") || {
    echo "improve-rollback: committed scan could not create a temp file" >&2
    return 2
  }
  if ! git log --format=%H "${base}..${head}" >"$shalist_tmp" 2>/dev/null; then
    rm -f "$shalist_tmp"
    echo "improve-rollback: committed scan git-log failed for ${base}..${head}" >&2
    return 2
  fi

  local hits="" sha difftmp status path old_path new_path
  while IFS= read -r sha; do
    [ -n "$sha" ] || continue
    difftmp=$(mktemp "${TMPDIR:-/tmp}/improve-rb-diff.XXXXXX") || {
      rm -f "$shalist_tmp"
      echo "improve-rollback: committed scan could not create a temp file" >&2
      return 2
    }
    if ! git diff-tree --no-commit-id --name-status -z -M -C -m --root --diff-filter=AMRCT -r "$sha" >"$difftmp" 2>/dev/null; then
      rm -f "$shalist_tmp" "$difftmp"
      echo "improve-rollback: committed scan git-diff-tree failed for commit $sha" >&2
      return 2
    fi
    while IFS= read -r -d '' status; do
      [ -n "$status" ] || continue
      case "$status" in
        R*|C*)
          IFS= read -r -d '' old_path || break
          IFS= read -r -d '' new_path || break
          if _is_sensitive_path "$new_path"; then
            hits="${hits}${new_path}"$'\n'
          fi
          ;;
        *)
          IFS= read -r -d '' path || break
          if _is_sensitive_path "$path"; then
            hits="${hits}${path}"$'\n'
          fi
          ;;
      esac
    done < "$difftmp"
    rm -f "$difftmp"
  done < "$shalist_tmp"
  rm -f "$shalist_tmp"

  [ -z "$hits" ] && return 0
  printf '%s' "$hits"
  return 1
}

# --scan-only: run the sensitive-file scan against the current repo's
# working-tree porcelain state, and — when --base is given — ALSO against
# the committed history range <base>..<head> (SEC-R4-MAJOR-1, redesigned per
# SEC-R5). No --orig/--work required. Same output contract as the guard
# inside cmd_rollback: silent + exit 0 on a clean scan; offending paths (one
# per line) on stderr + exit 3 on a hit in EITHER scan. Repo is never
# touched.
#
# --head defaults to HEAD only when --head is omitted (backward-compat for
# callers that mean "the current branch"). pipeline.md Step 7 MUST pass
# --head <work-branch> explicitly — see SEC-R5-CRIT-1 in the header comment:
# scanning ambient HEAD instead of the actual work branch is exactly the bug
# a mid-run branch switch (Step 5's arbitrary verify command) can exploit to
# bypass this gate.
cmd_scan_only() {
  local base="" head=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --base)
        [ $# -ge 2 ] || { echo "improve-rollback: --base needs a ref" >&2; return 2; }
        base="$2"; shift 2 ;;
      --head)
        [ $# -ge 2 ] || { echo "improve-rollback: --head needs a ref" >&2; return 2; }
        head="$2"; shift 2 ;;
      *) echo "improve-rollback: --scan-only takes no further arguments" >&2; return 2 ;;
    esac
  done

  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
    echo "improve-rollback: not inside a git work tree" >&2
    return 2
  }

  local sensitive_hits combined_hits=""
  if ! sensitive_hits=$(_scan_sensitive); then
    combined_hits="${combined_hits}${sensitive_hits}"
  fi

  if [ -n "$base" ]; then
    local effective_head="${head:-HEAD}"
    local committed_hits committed_status
    committed_hits=$(_scan_sensitive_committed "$base" "$effective_head")
    committed_status=$?
    if [ "$committed_status" -eq 2 ]; then
      # Fail closed: the committed scan could not run (bad base/head ref).
      # Do NOT report clean — that would let a committed secret past the
      # push gate.
      return 2
    fi
    [ "$committed_status" -eq 1 ] && combined_hits="${combined_hits}${committed_hits}"
  fi

  if [ -n "$combined_hits" ]; then
    echo "improve-rollback: sensitive-shaped file(s) found:" >&2
    printf '%s\n' "$combined_hits" | while IFS= read -r p; do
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

  [ -n "$record" ] || { echo "improve-rollback: refusing — --record is required" >&2; return 2; }

  if [ ! -r "$record" ]; then
    echo "improve-rollback: refusing — --record file missing or unreadable: $record" >&2
    return 2
  fi
  local recorded_work recorded_created_from
  recorded_work=$(sed -n 's/^work=//p' "$record" | head -n1)
  if [ "$recorded_work" != "$work" ]; then
    echo "improve-rollback: refusing — --record file does not confirm --work ($work); recorded work=${recorded_work:-<none>}" >&2
    return 2
  fi
  recorded_created_from=$(sed -n 's/^created_from=//p' "$record" | head -n1)
  if [ -z "$recorded_created_from" ] || ! git cat-file -e "${recorded_created_from}^{commit}" 2>/dev/null; then
    echo "improve-rollback: refusing — --record file's created_from= is missing or not a valid commit" >&2
    return 2
  fi
  if ! git merge-base --is-ancestor "$recorded_created_from" "refs/heads/$work" 2>/dev/null; then
    echo "improve-rollback: refusing — work branch ($work) head does not descend from recorded created_from ($recorded_created_from)" >&2
    return 2
  fi

  # --- HEAD must currently be ON --work, checked LAST among refusals ---
  # (SEC-R4-CRIT-1) Existence checks above are not enough: an arbitrary repo
  # verify command run earlier in the pipeline can leave HEAD on a different
  # branch (including --orig/main) while --work still exists. The WIP-commit
  # below must only ever land on --work, so HEAD is confirmed exactly here,
  # immediately before the first mutating git op.
  local current_branch
  current_branch=$(git symbolic-ref --short -q HEAD)
  if [ "$current_branch" != "$work" ]; then
    echo "improve-rollback: refusing — HEAD is not on the work branch ($work); currently on ${current_branch:-<detached>}" >&2
    return 2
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
  cmd_scan_only "$@"
  exit $?
fi

cmd_rollback "$@"
exit $?
