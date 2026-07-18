#!/bin/bash
# Untrusted-text rendering helpers for the codebase-improver skill (I6/I7).
#
# Repo-sourced text (candidate titles, evidence one-liners, TODO excerpts) is
# untrusted data (threat-model item 3/6). This hook is the ONLY way such text
# is allowed to become a branch-name fragment (slug) or to enter a commit/PR
# body (fence) — see docs/archive/review/improve-pipeline-plan.md, I6/I7.
#
# Subcommands:
#   slug
#       Reads a title on stdin; NEVER interprets it as shell — pure text
#       transform. Allow-list transform (SEC-F1): lowercase -> every
#       character outside [a-z0-9] collapsed to '-' (tr-based) -> trim
#       leading/trailing '-' -> truncate to 40 chars -> final check
#       ^[a-z0-9][a-z0-9-]*$. On success the slug is printed on stdout, exit
#       0. On failure (e.g. all-metacharacter input collapses to nothing)
#       nothing is printed and exit is 1 — the caller falls back to the
#       candidate id (already _validate_id-shaped, git-ref-safe).
#   fence [--prefix <label>]
#       Reads untrusted text on stdin, emits a tool-authored prefix line
#       "<label> (untrusted):" (default label "repo text") immediately above
#       a fenced code block containing the payload verbatim. Fence-breakout
#       hardening (SEC-R2-F1): the delimiter is
#       max(3, longest run of consecutive backticks in the payload + 1)
#       backticks (CommonMark nested-fence rule) so payload text can never
#       close the fence early. Exit 0 always (fence has no failure mode; any
#       stdin, including empty, renders).
#
# Exit codes: slug: 0 = valid slug printed / 1 = transform failed, nothing
#   printed. fence: always 0.
# Diagnostics go to stderr only; stdout carries only the rendered result.

set -u

usage() {
  cat >&2 <<'EOF'
Usage: improve-render.sh <subcommand>
  slug                       read title on stdin; emit allow-list slug or exit 1
  fence [--prefix <label>]   read untrusted text on stdin; emit fenced block
Exit: slug: 0 valid / 1 transform failed (nothing printed)
      fence: always 0
EOF
}

cmd_slug() {
  local title
  title=$(cat)

  local slug
  slug=$(printf '%s' "$title" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9' '-')
  slug=$(printf '%s' "$slug" | sed -e 's/^-*//' -e 's/-*$//')
  slug="${slug:0:40}"
  # Truncation can leave a trailing '-' if the cut landed mid-run of them.
  slug=$(printf '%s' "$slug" | sed -e 's/-*$//')

  if [[ "$slug" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
    printf '%s' "$slug"
    return 0
  fi
  return 1
}

cmd_fence() {
  local prefix="repo text"
  while [ $# -gt 0 ]; do
    case "$1" in
      --prefix)
        [ $# -ge 2 ] || { echo "improve-render: --prefix needs a label" >&2; return 2; }
        prefix="$2"; shift 2 ;;
      *) echo "improve-render: unknown fence argument: $1" >&2; return 2 ;;
    esac
  done

  local payload
  payload=$(cat)

  # Longest run of consecutive backticks anywhere in the payload; delimiter
  # is that run's length + 1, floored at 3 (CommonMark nested-fence rule) so
  # no payload line can ever close the fence early (SEC-R2-F1).
  local longest_run
  longest_run=$(printf '%s\n' "$payload" | grep -o '`\+' | awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }')
  local delim_len=$((longest_run + 1))
  [ "$delim_len" -lt 3 ] && delim_len=3

  local delim
  delim=$(printf '%*s' "$delim_len" '' | tr ' ' '`')

  printf '%s (untrusted):\n' "$prefix"
  printf '%s\n' "$delim"
  printf '%s\n' "$payload"
  printf '%s\n' "$delim"
  return 0
}

case "${1:-}" in
  slug)  shift; cmd_slug "$@" ;;
  fence) shift; cmd_fence "$@" ;;
  *)     usage; exit 2 ;;
esac
