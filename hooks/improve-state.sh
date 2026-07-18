#!/bin/bash
# State CLI for the codebase-improver skill — the single owner of the
# improve state file and the single trusted read path for the improve
# config. Mirrors the trust/atomicity model of the sibling repo's
# retro-state.sh (hardened for the stricter threat model of editing
# executable application code — see docs/archive/review/improve-pipeline-plan.md).
#
# Config: ~/.claude/improve.config.json   (override: IMPROVE_CONFIG)
# State:  ~/.claude/state/improve.json    (override: IMPROVE_STATE)
# Clock:  IMPROVE_NOW (epoch seconds) overrides `date +%s` — every time
#         computation (last_run, decline until, ledger at) derives from
#         it, so tests pin absolute timestamps deterministically.
#
# Subcommands:
#   config [--json]
#       Merged defaults+repo config for the CWD repo (git rev-parse
#       --show-toplevel). Config is OPTIONAL: an absent/untrusted/invalid
#       config yields the built-in defaults. Budgets are clamped to their
#       hard ceilings before emission (SEC-F5); over-ceiling values emit
#       the ceiling plus a stderr note. Unknown keys under defaults/
#       repos.<path> are dropped with a stderr note (closed key set).
#       enabled:false for the CWD repo -> exit 3 (distinct code so the
#       skill can print the opt-out message).
#   show [--json]
#       Full state document (trust-gated; corrupt state is quarantined
#       and reseeded).
#   ledger [--json]
#       Ledger slice ({shipped, declined}) for the CWD repo.
#   mark-shipped <candidate-id> --pr <url>
#       Records a shipped entry {pr, at}; removes any declined entry for
#       the same id in the SAME atomic write (declined -> shipped path).
#   mark-declined <candidate-id> --reason <text> [--days <n>]
#       Records a declined entry {reason, until, at}. --days sets
#       until = now + days*86400 (re-eligible after expiry); omitted ->
#       until = null (permanent decline). Exits 2, state untouched, if
#       the id is already shipped (ledger exclusivity: shipped is
#       terminal).
#   mark-run
#       Stamps repos.<path>.last_run = now (ISO) for the CWD repo.
#
# Exit codes: 0 ok / 1 operational failure / 2 usage or validation error
#   (state untouched) / 3 opted-out via enabled:false (config only).
# Diagnostics always go to stderr; --json output is always a single JSON
# document on stdout produced via jq --arg/--argjson (never string
# interpolation).
#
# Trust boundary: config and state are honored only as regular,
# non-symlink, user-owned files (_trusted_file). An untrusted/absent
# config falls back to defaults; an untrusted/absent state file is
# treated as "no state" (reseeded on next write). Corrupt state JSON is
# quarantined to improve.json.corrupt.<epoch>.<pid>.<random> and reseeded
# empty (the pid/random suffix guarantees uniqueness even when two
# corruptions happen under the same pinned IMPROVE_NOW second). Writes
# are atomic: mktemp in the state dir + chmod 0600 + mv, refusing to
# write through a symlinked target; the state dir is created 0700.
#
# Invariant (I4): this script is the ONLY code that opens
# improve.config.json / state/improve.json (grep-enforced repo-wide).
# State is never committed to any repo (schema note only — this script
# never touches git add/commit).
#
# State schema (version 1):
#   {version:1, repos:{<toplevel-path>:{
#     last_run:<iso|null>,
#     shipped:{<id>:{pr:<url>, at:<iso>}},
#     declined:{<id>:{reason:<string>, until:<iso|null>, at:<iso>}}
#   }}}
#
# Candidate id chokepoint (_validate_id): ^[0-9a-f]{16}$ — anything else
# exits 2 with state untouched (mark-shipped/mark-declined only).

set -u

CONFIG="${IMPROVE_CONFIG:-$HOME/.claude/improve.config.json}"
STATE="${IMPROVE_STATE:-$HOME/.claude/state/improve.json}"

# Budget hard ceilings (SEC-F5) — config values are clamped to these,
# never re-clamped by pipeline consumers.
CEIL_MAX_PRS=5
CEIL_MAX_FILES=20
CEIL_MAX_LINES=1000
CEIL_MAX_SHORTLIST=20

usage() {
  cat >&2 <<'EOF'
Usage: improve-state.sh <subcommand>
  config [--json]                              merged defaults+repo config for CWD repo
  show [--json]                                 full state (trust-gated)
  ledger [--json]                               ledger slice for CWD repo
  mark-shipped <candidate-id> --pr <url>        record a shipped candidate
  mark-declined <candidate-id> --reason <text> [--days <n>]
                                                 record a declined candidate
  mark-run                                      stamp last_run for CWD repo
Env: IMPROVE_CONFIG, IMPROVE_STATE, IMPROVE_NOW (epoch seconds; test clock seam)
Exit: 0 ok / 1 operational / 2 usage-validation / 3 opted-out (config only)
EOF
}

_now() { printf '%s' "${IMPROVE_NOW:-$(date +%s)}"; }
_now_iso() { jq -nr --argjson n "$(_now)" '$n | todate'; }

_trusted_file() {
  [ -f "$1" ] && ! [ -L "$1" ] && [ -O "$1" ]
}

# Repo key = exact `git rev-parse --show-toplevel` output. Empty when not
# inside a git work tree (callers treat that as an operational failure).
_repo_key() {
  git rev-parse --show-toplevel 2>/dev/null
}

_default_config() {
  jq -nc \
    --argjson max_prs "$CEIL_MAX_PRS" \
    '{
      version: 1,
      defaults: {
        tasks: {cleanup: true, coverage: true},
        budgets: {
          max_prs_per_run: 1,
          max_files_per_pr: 5,
          max_lines_per_pr: 200,
          max_candidates_shortlist: 5
        },
        self_review: "agent-review"
      },
      repos: {}
    }'
}

# Emit the trusted config document, filtered to the closed key set. An
# absent/untrusted/invalid config falls back to defaults (config is
# OPTIONAL). Unknown keys under defaults/repos.<path> are dropped with a
# stderr note.
_config_json() {
  if ! _trusted_file "$CONFIG"; then
    _default_config
    return 0
  fi
  local raw
  raw=$(jq -c . "$CONFIG" 2>/dev/null) || {
    echo "improve-state: config is not valid JSON: $CONFIG; using defaults" >&2
    _default_config
    return 0
  }

  local known_defaults='["tasks","budgets","self_review"]'
  local known_repo='["enabled","base_branch","verify","coverage_command"]'

  local dropped
  dropped=$(jq -r --argjson known "$known_defaults" \
    '(.defaults // {}) | keys[] | select(. as $k | $known | index($k) | not)' <<<"$raw")
  if [ -n "$dropped" ]; then
    echo "improve-state: ignoring unknown defaults key(s): $(printf '%s' "$dropped" | tr '\n' ' ')" >&2
  fi

  local repo_path
  while IFS= read -r repo_path; do
    [ -n "$repo_path" ] || continue
    local rdropped
    rdropped=$(jq -r --arg p "$repo_path" --argjson known "$known_repo" \
      '.repos[$p] | keys[] | select(. as $k | $known | index($k) | not)' <<<"$raw")
    if [ -n "$rdropped" ]; then
      echo "improve-state: ignoring unknown repos.\"$repo_path\" key(s): $(printf '%s' "$rdropped" | tr '\n' ' ')" >&2
    fi
  done < <(jq -r '.repos // {} | keys[]' <<<"$raw")

  jq -c --argjson known_d "$known_defaults" --argjson known_r "$known_repo" '
    .version = 1
    | .defaults = ((.defaults // {}) | with_entries(select(.key as $k | $known_d | index($k))))
    | .repos = ((.repos // {}) | with_entries(.value |= with_entries(select(.key as $k | $known_r | index($k)))))
  ' <<<"$raw"
}

# Merge built-in defaults with the trusted config's defaults+repo overrides
# for $1 (a repo toplevel path), clamp budgets to their hard ceilings, and
# emit the resulting merged document. Also emits stderr notes for any
# budget value clamped down from an over-ceiling config value.
_merged_config_for_repo() {
  local repo_key="$1" cfg base merged over
  cfg=$(_config_json)
  base=$(_default_config)

  # NOTE: jq's `//` treats `false` as null-like, which would silently flip
  # an explicit enabled:false back to true — `has("enabled")` avoids that.
  merged=$(jq -c --argjson cfg "$cfg" --arg repo "$repo_key" '
    (.defaults) as $d
    | ($cfg.defaults // {}) as $cd
    | ($cfg.repos[$repo] // {}) as $cr
    | {
        version: 1,
        tasks: ($d.tasks + ($cd.tasks // {})),
        budgets: ($d.budgets + ($cd.budgets // {})),
        self_review: ($cd.self_review // $d.self_review),
        enabled: (if ($cr | has("enabled")) then $cr.enabled else true end),
        base_branch: ($cr.base_branch // null),
        verify: ($cr.verify // []),
        coverage_command: ($cr.coverage_command // null)
      }
  ' <<<"$base")

  over=$(jq -r --argjson c_prs "$CEIL_MAX_PRS" --argjson c_files "$CEIL_MAX_FILES" \
    --argjson c_lines "$CEIL_MAX_LINES" --argjson c_list "$CEIL_MAX_SHORTLIST" '
    .budgets
    | to_entries[]
    | . as $e
    | ({max_prs_per_run: $c_prs, max_files_per_pr: $c_files,
        max_lines_per_pr: $c_lines, max_candidates_shortlist: $c_list}[$e.key]) as $ceil
    | select($ceil != null and ($e.value > $ceil))
    | "\($e.key)=\($ceil)"
  ' <<<"$merged")
  if [ -n "$over" ]; then
    while IFS= read -r note; do
      [ -n "$note" ] || continue
      echo "improve-state: budget ${note%%=*} exceeds ceiling; clamped to ${note##*=}" >&2
    done <<<"$over"
  fi

  jq -c --argjson c_prs "$CEIL_MAX_PRS" --argjson c_files "$CEIL_MAX_FILES" \
    --argjson c_lines "$CEIL_MAX_LINES" --argjson c_list "$CEIL_MAX_SHORTLIST" '
    .budgets.max_prs_per_run = ([.budgets.max_prs_per_run, $c_prs] | min)
    | .budgets.max_files_per_pr = ([.budgets.max_files_per_pr, $c_files] | min)
    | .budgets.max_lines_per_pr = ([.budgets.max_lines_per_pr, $c_lines] | min)
    | .budgets.max_candidates_shortlist = ([.budgets.max_candidates_shortlist, $c_list] | min)
  ' <<<"$merged"
}

_fresh_state() {
  jq -nc '{version: 1, repos: {}}'
}

# Atomic write; never through a symlink. State dir created 0700.
_write_state() {
  local doc="$1" dir tmp
  dir=$(dirname "$STATE")
  mkdir -p -m 0700 "$dir" 2>/dev/null || true
  if [ -L "$STATE" ]; then
    echo "improve-state: refusing to write through symlinked state file: $STATE" >&2
    return 1
  fi
  tmp=$(mktemp "$dir/.improve.XXXXXX") || return 1
  printf '%s\n' "$doc" > "$tmp"
  chmod 0600 "$tmp" 2>/dev/null || true
  mv "$tmp" "$STATE"
}

# Emit the state document. An absent or untrusted state file emits
# nothing (readers treat that as "no state"). Corrupt JSON is quarantined
# and reseeded, then the fresh document is emitted.
_state_json() {
  [ -e "$STATE" ] || return 0
  if ! _trusted_file "$STATE"; then
    echo "improve-state: state file failed the trust gate (symlink/non-regular/foreign-owned); treating as absent" >&2
    return 0
  fi
  if ! jq -e . "$STATE" >/dev/null 2>&1; then
    # Append PID + RANDOM (not just epoch seconds) so two corruptions under
    # the same pinned IMPROVE_NOW second never clobber each other's
    # quarantine file (T-F4).
    local quarantine="${STATE}.corrupt.$(_now).$$.${RANDOM}"
    mv "$STATE" "$quarantine" 2>/dev/null || true
    echo "improve-state: corrupt state quarantined to $quarantine; reseeding" >&2
    _write_state "$(_fresh_state)" || return 0
  fi
  cat "$STATE" 2>/dev/null
}

_validate_id() {
  [[ "$1" =~ ^[0-9a-f]{16}$ ]]
}

# Ensure the repo entry exists in $1 (a state doc) for $2 (repo key);
# returns the augmented doc on stdout.
_ensure_repo_entry() {
  jq -c --arg repo "$2" \
    '.repos[$repo] = ((.repos[$repo] // {last_run: null, shipped: {}, declined: {}}))' \
    <<<"$1"
}

cmd_config() {
  local as_json=0
  case "${1:-}" in
    --json) as_json=1 ;;
    "") ;;
    *) echo "improve-state: unknown config argument: $1" >&2; return 2 ;;
  esac

  local repo_key
  repo_key=$(_repo_key)
  if [ -z "$repo_key" ]; then
    echo "improve-state: not inside a git work tree" >&2
    return 1
  fi

  local merged enabled
  merged=$(_merged_config_for_repo "$repo_key")
  enabled=$(jq -r '.enabled' <<<"$merged")

  if [ "$as_json" -eq 1 ]; then
    printf '%s\n' "$merged"
  else
    jq . <<<"$merged"
  fi

  if [ "$enabled" = "false" ]; then
    return 3
  fi
  return 0
}

cmd_show() {
  local as_json=0
  [ "${1:-}" = "--json" ] && as_json=1
  local state
  state=$(_state_json)
  [ -n "$state" ] || state=$(_fresh_state)
  if [ "$as_json" -eq 1 ]; then
    printf '%s\n' "$state"
  else
    jq . <<<"$state"
  fi
}

cmd_ledger() {
  local as_json=0
  [ "${1:-}" = "--json" ] && as_json=1

  local repo_key
  repo_key=$(_repo_key)
  if [ -z "$repo_key" ]; then
    echo "improve-state: not inside a git work tree" >&2
    return 1
  fi

  local state slice
  state=$(_state_json)
  [ -n "$state" ] || state=$(_fresh_state)
  slice=$(jq -c --arg repo "$repo_key" \
    '.repos[$repo] // {shipped: {}, declined: {}} | {shipped, declined}' \
    <<<"$state")

  if [ "$as_json" -eq 1 ]; then
    printf '%s\n' "$slice"
  else
    jq . <<<"$slice"
  fi
}

cmd_mark_shipped() {
  local id="${1:-}" pr=""
  [ -n "$id" ] || { echo "improve-state: mark-shipped needs a candidate id" >&2; return 2; }
  shift || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --pr)
        [ $# -ge 2 ] || { echo "improve-state: --pr needs a url" >&2; return 2; }
        pr="$2"; shift 2 ;;
      *) echo "improve-state: unknown mark-shipped argument: $1" >&2; return 2 ;;
    esac
  done
  [ -n "$pr" ] || { echo "improve-state: mark-shipped needs --pr <url>" >&2; return 2; }

  _validate_id "$id" || { echo "improve-state: invalid candidate id: $id" >&2; return 2; }

  local repo_key
  repo_key=$(_repo_key)
  if [ -z "$repo_key" ]; then
    echo "improve-state: not inside a git work tree" >&2
    return 1
  fi

  local state
  state=$(_state_json)
  [ -n "$state" ] || state=$(_fresh_state)
  state=$(_ensure_repo_entry "$state" "$repo_key")

  # Shipped is terminal; recording it here also removes any prior declined
  # entry for the same id in the SAME atomic write (declined -> shipped).
  state=$(jq -c --arg repo "$repo_key" --arg id "$id" --arg pr "$pr" --arg at "$(_now_iso)" '
    .repos[$repo].shipped[$id] = {pr: $pr, at: $at}
    | .repos[$repo].declined |= del(.[$id])
  ' <<<"$state")

  _write_state "$state"
}

cmd_mark_declined() {
  local id="${1:-}" reason="" days=""
  [ -n "$id" ] || { echo "improve-state: mark-declined needs a candidate id" >&2; return 2; }
  shift || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --reason)
        [ $# -ge 2 ] || { echo "improve-state: --reason needs text" >&2; return 2; }
        reason="$2"; shift 2 ;;
      --days)
        [ $# -ge 2 ] || { echo "improve-state: --days needs a number" >&2; return 2; }
        days="$2"; shift 2 ;;
      *) echo "improve-state: unknown mark-declined argument: $1" >&2; return 2 ;;
    esac
  done
  [ -n "$reason" ] || { echo "improve-state: mark-declined needs --reason <text>" >&2; return 2; }
  if [ -n "$days" ]; then
    case "$days" in
      ''|*[!0-9]*) echo "improve-state: --days must be a non-negative integer" >&2; return 2 ;;
    esac
  fi

  _validate_id "$id" || { echo "improve-state: invalid candidate id: $id" >&2; return 2; }

  local repo_key
  repo_key=$(_repo_key)
  if [ -z "$repo_key" ]; then
    echo "improve-state: not inside a git work tree" >&2
    return 1
  fi

  local state
  state=$(_state_json)
  [ -n "$state" ] || state=$(_fresh_state)
  state=$(_ensure_repo_entry "$state" "$repo_key")

  # Ledger exclusivity (TEST-F7): shipped is terminal — mark-declined on a
  # shipped id is rejected untouched.
  if jq -e --arg repo "$repo_key" --arg id "$id" \
    '.repos[$repo].shipped | has($id)' <<<"$state" >/dev/null 2>&1; then
    echo "improve-state: candidate $id is already shipped; cannot decline" >&2
    return 2
  fi

  local until
  if [ -n "$days" ]; then
    until=$(jq -nr --argjson n "$(_now)" --argjson d "$days" '($n + $d * 86400) | todate')
  else
    until="null"
  fi

  state=$(jq -c --arg repo "$repo_key" --arg id "$id" --arg reason "$reason" \
    --argjson until "$( [ "$until" = "null" ] && echo null || jq -nc --arg u "$until" '$u')" \
    --arg at "$(_now_iso)" \
    '.repos[$repo].declined[$id] = {reason: $reason, until: $until, at: $at}' \
    <<<"$state")

  _write_state "$state"
}

cmd_mark_run() {
  local repo_key
  repo_key=$(_repo_key)
  if [ -z "$repo_key" ]; then
    echo "improve-state: not inside a git work tree" >&2
    return 1
  fi

  local state
  state=$(_state_json)
  [ -n "$state" ] || state=$(_fresh_state)
  state=$(_ensure_repo_entry "$state" "$repo_key")
  state=$(jq -c --arg repo "$repo_key" --arg now "$(_now_iso)" \
    '.repos[$repo].last_run = $now' <<<"$state")

  _write_state "$state"
}

command -v jq >/dev/null 2>&1 || {
  echo "improve-state: jq is required" >&2
  exit 1
}

case "${1:-}" in
  config)        shift; cmd_config "$@" ;;
  show)          shift; cmd_show "$@" ;;
  ledger)        shift; cmd_ledger "$@" ;;
  mark-shipped)  shift; cmd_mark_shipped "$@" ;;
  mark-declined) shift; cmd_mark_declined "$@" ;;
  mark-run)      shift; cmd_mark_run "$@" ;;
  *)             usage; exit 2 ;;
esac
