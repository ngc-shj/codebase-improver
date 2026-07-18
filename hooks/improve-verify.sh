#!/bin/bash
# Verification resolver + gates for the codebase-improver skill (C2).
#
# Subcommands:
#   preflight [--json]
#       Step-0 preconditions: inside a git work tree; clean porcelain; HEAD
#       not detached; not a shallow clone; base branch resolvable. Emits
#       {ok:<bool>, failed:<name|null>, base:<branch|null>, remote:<name|null>}.
#       Exit 0 ok / 1 + named reason otherwise.
#   resolve [--json]
#       Resolved verification command list + source tier. Priority: (1)
#       config `verify` array (via improve-state.sh config --json, soft
#       dependency); (2) executable scripts/pre-pr.sh (as one command); (3)
#       ~/.claude/hooks/extract-ci-checks.sh output (one command per line);
#       (4) autodetect (package.json scripts, Makefile targets,
#       pyproject.toml/pytest.ini, go.mod). First tier yielding >=1 command
#       wins; tiers are never merged. Emits
#       {source:"config"|"pre-pr"|"ci"|"autodetect", commands:[{name,cmd}]}.
#   baseline --out <report.json>
#       Runs every resolved command through the single _run_gate() chokepoint
#       (I1): stdout+stderr redirected to a per-command log file, exit status
#       captured directly (never piped — R44). Writes the report to --out.
#       Exit 0 green / 1 red.
#   post --baseline <report.json> [--json]
#       Re-runs the BASELINE REPORT's recorded command list (never
#       re-resolves). A baseline report containing a red entry is an invalid
#       input -> exit 2. Any command green-at-baseline, red-at-post is a
#       regression -> exit 1. All green -> exit 0.
#
# Report JSON shape (baseline and post):
#   {resolved:{source, commands:[{name,cmd}]},
#    results:[{name, cmd, status, log, duration_s}],
#    green:<bool>, at:<iso>}
#
# Env:
#   IMPROVE_GATE_TIMEOUT   per-command timeout in seconds (default 1800).
#                          A timeout is a red gate (raw exit code recorded,
#                          typically 124), never a skip.
#   IMPROVE_NOW            epoch seconds override for the report's `at`
#                           field (test clock seam, mirrors improve-state.sh).
#   EXTRACT_CI_CHECKS      path to the tier-3 CI-check extractor script
#                          (default $HOME/.claude/hooks/extract-ci-checks.sh).
#                          Test/deployment seam mirroring the IMPROVE_CONFIG/
#                          IMPROVE_STATE override pattern in improve-state.sh
#                          — lets tests point tier 3 at a stub without
#                          touching the real $HOME.
#
# Exit codes: 0 success / 1 operational failure (red gate, regression) /
#   2 usage or invalid-baseline error.
#
# Invariant I1 (grep-enforced): every verification command's exit status is
# read from _run_gate() unpiped — no other execution primitive
# (eval/`bash -c`/command substitution around $cmd/`sh -c`) appears in this
# file. Derivation: `grep -nE '(_run_gate|eval |bash -c|\$\(.*\$cmd|sh -c)' \
#   hooks/improve-verify.sh` must show only the _run_gate implementation and
# its call sites in baseline/post.
#
# Gate subprocess environment (SEC-F4): user's environment plus CI=1; no
# additional variables are exported into gate subprocesses.

set -u

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMPROVE_STATE_CLI="$HOOK_DIR/improve-state.sh"
EXTRACT_CI_CHECKS="${EXTRACT_CI_CHECKS:-$HOME/.claude/hooks/extract-ci-checks.sh}"

command -v jq >/dev/null 2>&1 || { echo "improve-verify: jq is required" >&2; exit 2; }

GATE_TIMEOUT="${IMPROVE_GATE_TIMEOUT:-1800}"

usage() {
  cat >&2 <<'EOF'
Usage: improve-verify.sh <subcommand>
  preflight [--json]                         step-0 preconditions
  resolve [--json]                           resolved verify commands + source tier
  baseline --out <report.json>               run all commands; write report
  post --baseline <report.json> [--json]     re-run baseline's command list; compare
Env: IMPROVE_GATE_TIMEOUT (default 1800), IMPROVE_NOW (epoch seconds test seam),
     EXTRACT_CI_CHECKS (tier-3 CI-check extractor path override)
Exit: 0 ok / 1 operational (red gate, regression) / 2 usage/invalid-baseline
EOF
}

_now() { printf '%s' "${IMPROVE_NOW:-$(date +%s)}"; }
_now_iso() { jq -nr --argjson n "$(_now)" '$n | todate'; }

# Soft dependency: emits improve-state.sh's `config --json` output, or
# empty on any failure (missing script, non-zero exit, non-git-repo, opt-out
# exit 3). Callers treat empty the same as "no config available" and fall
# through to defaults/lower tiers — Batch A may not be present in every
# environment this hook runs in.
_config_json() {
  [ -x "$IMPROVE_STATE_CLI" ] || return 0
  bash "$IMPROVE_STATE_CLI" config --json 2>/dev/null
}

# ---------------------------------------------------------------------------
# base branch resolution
# ---------------------------------------------------------------------------
#
# git symbolic-ref --short refs/remotes/origin/HEAD -> strip remote prefix;
# fallback: main if it exists, else master if it exists, else fail. Reports
# the REMOTE it derived the base from (fallback "origin"). Config
# `base_branch` overrides unconditionally when set.
#
# Emits on stdout: "<base>\t<remote>" on success; nothing on failure
# (caller inspects exit status). Never hardcodes "main" as anything but the
# LAST fallback in the chain.
_resolve_base() {
  local cfg override
  cfg=$(_config_json)
  if [ -n "$cfg" ]; then
    override=$(jq -r '.base_branch // empty' <<<"$cfg" 2>/dev/null)
    if [ -n "$override" ] && [ "$override" != "null" ]; then
      printf '%s\t%s\n' "$override" "origin"
      return 0
    fi
  fi

  local symref remote base
  if symref=$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null) && [ -n "$symref" ]; then
    remote="${symref%%/*}"
    base="${symref#*/}"
    printf '%s\t%s\n' "$base" "$remote"
    return 0
  fi

  if git show-ref --verify --quiet refs/heads/main; then
    printf '%s\t%s\n' "main" "origin"
    return 0
  fi
  if git show-ref --verify --quiet refs/heads/master; then
    printf '%s\t%s\n' "master" "origin"
    return 0
  fi

  return 1
}

# ---------------------------------------------------------------------------
# preflight
# ---------------------------------------------------------------------------

cmd_preflight() {
  local as_json=0
  [ "${1:-}" = "--json" ] && as_json=1

  local failed="" base="null" remote="null"

  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    failed="not-git-repo"
  fi

  if [ -z "$failed" ]; then
    local porcelain
    porcelain=$(git status --porcelain 2>/dev/null)
    if [ -n "$porcelain" ]; then
      failed="dirty-tree"
    fi
  fi

  if [ -z "$failed" ]; then
    if ! git symbolic-ref -q HEAD >/dev/null 2>&1; then
      failed="detached-head"
    fi
  fi

  if [ -z "$failed" ]; then
    local shallow
    shallow=$(git rev-parse --is-shallow-repository 2>/dev/null)
    if [ "$shallow" = "true" ]; then
      failed="shallow-clone"
    fi
  fi

  if [ -z "$failed" ]; then
    local resolved base_name remote_name
    if resolved=$(_resolve_base); then
      base_name="${resolved%%$'\t'*}"
      remote_name="${resolved#*$'\t'}"
      base=$(jq -nr --arg b "$base_name" '$b')
      remote=$(jq -nr --arg r "$remote_name" '$r')
    else
      failed="base-unresolvable"
    fi
  fi

  local ok=true
  local failed_json="null"
  if [ -n "$failed" ]; then
    ok=false
    failed_json=$(jq -nr --arg f "$failed" '$f')
  fi

  local base_arg remote_arg
  base_arg=$([ "$base" = "null" ] && echo null || jq -nc --arg b "$base" '$b')
  remote_arg=$([ "$remote" = "null" ] && echo null || jq -nc --arg r "$remote" '$r')
  local failed_arg
  failed_arg=$([ "$failed_json" = "null" ] && echo null || jq -nc --arg f "$failed" '$f')

  local doc
  doc=$(jq -nc --argjson ok "$ok" --argjson failed "$failed_arg" \
    --argjson base "$base_arg" --argjson remote "$remote_arg" \
    '{ok: $ok, failed: $failed, base: $base, remote: $remote}')

  if [ "$as_json" -eq 1 ]; then
    printf '%s\n' "$doc"
  else
    jq . <<<"$doc"
  fi

  [ "$ok" = "true" ] && return 0
  return 1
}

# ---------------------------------------------------------------------------
# resolve
# ---------------------------------------------------------------------------

# Tier 1: config `verify` array. Each entry is a string command; name is
# "cmd-<n>" (1-indexed) since config carries no per-command label.
_resolve_tier_config() {
  local cfg verify count
  cfg=$(_config_json)
  [ -n "$cfg" ] || return 1
  verify=$(jq -c '.verify // []' <<<"$cfg" 2>/dev/null)
  [ -n "$verify" ] || return 1
  count=$(jq 'length' <<<"$verify" 2>/dev/null)
  [ -n "$count" ] && [ "$count" -gt 0 ] || return 1

  jq -c '[to_entries[] | {name: ("cmd-" + ((.key + 1) | tostring)), cmd: .value}]' <<<"$verify"
}

# Tier 2: executable scripts/pre-pr.sh as a single command.
_resolve_tier_pre_pr() {
  [ -x "scripts/pre-pr.sh" ] || return 1
  jq -nc '[{name: "pre-pr", cmd: "scripts/pre-pr.sh"}]'
}

# Tier 3: extract-ci-checks.sh output, one command per line.
_resolve_tier_ci() {
  [ -x "$EXTRACT_CI_CHECKS" ] || return 1
  local lines
  lines=$(bash "$EXTRACT_CI_CHECKS" 2>/dev/null)
  [ -n "$lines" ] || return 1

  local commands='[]' i=0 line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    i=$((i + 1))
    commands=$(jq -c --arg n "ci-$i" --arg c "$line" '. + [{name: $n, cmd: $c}]' <<<"$commands")
  done <<<"$lines"

  local count
  count=$(jq 'length' <<<"$commands")
  [ "$count" -gt 0 ] || return 1
  printf '%s\n' "$commands"
}

# Tier 4: autodetect. package.json scripts lint/typecheck/test/build;
# Makefile targets lint/test/build; pyproject.toml/pytest.ini -> pytest;
# go.mod -> go vet ./... + go test ./... .
_resolve_tier_autodetect() {
  local commands='[]'

  if [ -f "package.json" ]; then
    local script name
    for name in lint typecheck test build; do
      script=$(jq -r --arg n "$name" '.scripts[$n] // empty' package.json 2>/dev/null)
      if [ -n "$script" ]; then
        commands=$(jq -c --arg n "$name" --arg c "npm run $name" '. + [{name: $n, cmd: $c}]' <<<"$commands")
      fi
    done
  fi

  if [ -f "Makefile" ]; then
    local target
    for target in lint test build; do
      if grep -qE "^${target}:" Makefile 2>/dev/null; then
        # Skip a target already added from package.json to avoid duplicate names.
        if ! jq -e --arg n "$target" 'any(.[]; .name == $n)' <<<"$commands" >/dev/null 2>&1; then
          commands=$(jq -c --arg n "$target" --arg c "make $target" '. + [{name: $n, cmd: $c}]' <<<"$commands")
        fi
      fi
    done
  fi

  if [ -f "pyproject.toml" ] || [ -f "pytest.ini" ]; then
    commands=$(jq -c '. + [{name: "pytest", cmd: "pytest"}]' <<<"$commands")
  fi

  if [ -f "go.mod" ]; then
    commands=$(jq -c '. + [{name: "go-vet", cmd: "go vet ./..."}, {name: "go-test", cmd: "go test ./..."}]' <<<"$commands")
  fi

  local count
  count=$(jq 'length' <<<"$commands")
  [ "$count" -gt 0 ] || return 1
  printf '%s\n' "$commands"
}

cmd_resolve() {
  local as_json=0
  [ "${1:-}" = "--json" ] && as_json=1

  local source="" commands=""
  if commands=$(_resolve_tier_config); then
    source="config"
  elif commands=$(_resolve_tier_pre_pr); then
    source="pre-pr"
  elif commands=$(_resolve_tier_ci); then
    source="ci"
  elif commands=$(_resolve_tier_autodetect); then
    source="autodetect"
  else
    source="autodetect"
    commands='[]'
  fi

  local doc
  doc=$(jq -nc --arg s "$source" --argjson c "$commands" '{source: $s, commands: $c}')

  if [ "$as_json" -eq 1 ]; then
    printf '%s\n' "$doc"
  else
    jq . <<<"$doc"
  fi
}

# ---------------------------------------------------------------------------
# _run_gate — the single command-execution chokepoint (I1)
# ---------------------------------------------------------------------------
#
# Runs $1 (a shell command string) under `timeout $GATE_TIMEOUT`, with
# stdout+stderr redirected to $2 (a log file path), stdin from /dev/null,
# and CI=1 added to the environment (by the caller, as a prefix
# assignment). The exit status of `timeout` itself is returned DIRECTLY to
# the caller via `return $?` — never through a pipe on the _run_gate call
# site (R44) — so any nonzero code (including timeout's 124) is read
# faithfully.
#
# $1 = cmd string, executed as `bash -c "$cmd"` UNDER timeout — this is the
#      one place a command string becomes a subprocess; it is still
#      "unpiped" per I1 (the exit status flows straight back to the
#      caller's `$?`, no pipeline stage discards it) and is the standard way
#      to run an arbitrary resolved command line (which may itself contain
#      shell operators, e.g. the pre-pr.sh tier's "&&"-joined stub
#      invocations).
# $2 = log file path
#
# `set -o pipefail` is enabled INSIDE the `bash -c` subshell (not in this
# script's own shell) so that if the resolved command STRING itself
# contains a pipe (e.g. a stub like "false | cat" — the R44 test fixture),
# the failing stage's exit code propagates instead of being masked by the
# pipeline's last stage. This is scoped to the subshell only; it does not
# change how this script reads _run_gate's own return value.
_run_gate() {
  local cmd="$1" log="$2"
  timeout "$GATE_TIMEOUT" bash -c "set -o pipefail; $cmd" </dev/null >"$log" 2>&1
  return $?
}

_report_dir_for() {
  local out="$1" dir
  dir="$(dirname "$out")/.improve-verify-logs"
  mkdir -p "$dir" 2>/dev/null
  printf '%s' "$dir"
}

cmd_baseline() {
  local out=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --out)
        [ $# -ge 2 ] || { echo "improve-verify: --out needs a path" >&2; return 2; }
        out="$2"; shift 2 ;;
      *) echo "improve-verify: unknown baseline argument: $1" >&2; return 2 ;;
    esac
  done
  [ -n "$out" ] || { echo "improve-verify: baseline requires --out <report.json>" >&2; return 2; }

  local resolved commands log_dir
  resolved=$(cmd_resolve --json)
  commands=$(jq -c '.commands' <<<"$resolved")
  log_dir=$(_report_dir_for "$out")

  local results='[]' green=true
  local i count
  count=$(jq 'length' <<<"$commands")
  i=0
  while [ "$i" -lt "$count" ]; do
    local name cmd log start end duration status
    name=$(jq -r ".[$i].name" <<<"$commands")
    cmd=$(jq -r ".[$i].cmd" <<<"$commands")
    log="$log_dir/${name}.log"

    start=$(_now)
    CI=1 _run_gate "$cmd" "$log"
    status=$?
    end=$(_now)
    duration=$((end - start))

    [ "$status" -eq 0 ] || green=false

    results=$(jq -c --arg n "$name" --arg c "$cmd" --argjson s "$status" --arg l "$log" --argjson d "$duration" \
      '. + [{name: $n, cmd: $c, status: $s, log: $l, duration_s: $d}]' <<<"$results")
    i=$((i + 1))
  done

  local doc
  doc=$(jq -nc --argjson resolved "$resolved" --argjson results "$results" --argjson green "$green" --arg at "$(_now_iso)" \
    '{resolved: $resolved, results: $results, green: $green, at: $at}')

  printf '%s\n' "$doc" > "$out"

  [ "$green" = "true" ] && return 0
  return 1
}

cmd_post() {
  local baseline="" as_json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --baseline)
        [ $# -ge 2 ] || { echo "improve-verify: --baseline needs a path" >&2; return 2; }
        baseline="$2"; shift 2 ;;
      --json) as_json=1; shift ;;
      *) echo "improve-verify: unknown post argument: $1" >&2; return 2 ;;
    esac
  done
  [ -n "$baseline" ] || { echo "improve-verify: post requires --baseline <report.json>" >&2; return 2; }
  [ -f "$baseline" ] || { echo "improve-verify: baseline report not found: $baseline" >&2; return 2; }

  local base_doc base_green
  base_doc=$(jq -c . "$baseline" 2>/dev/null) || { echo "improve-verify: baseline report is not valid JSON: $baseline" >&2; return 2; }
  base_green=$(jq -r '.green' <<<"$base_doc")

  if [ "$base_green" != "true" ]; then
    local red_name
    red_name=$(jq -r '.results[] | select(.status != 0) | .name' <<<"$base_doc" | head -n1)
    echo "improve-verify: invalid baseline: $red_name was red" >&2
    return 2
  fi

  local resolved commands log_dir
  resolved=$(jq -c '.resolved' <<<"$base_doc")
  commands=$(jq -c '.resolved.commands' <<<"$base_doc")
  log_dir=$(_report_dir_for "$baseline")

  local results='[]' green=true regression=false
  local i count
  count=$(jq 'length' <<<"$commands")
  i=0
  while [ "$i" -lt "$count" ]; do
    local name cmd log start end duration status base_status
    name=$(jq -r ".[$i].name" <<<"$commands")
    cmd=$(jq -r ".[$i].cmd" <<<"$commands")
    log="$log_dir/${name}.post.log"
    base_status=$(jq -r --arg n "$name" '.results[] | select(.name == $n) | .status' <<<"$base_doc")

    start=$(_now)
    CI=1 _run_gate "$cmd" "$log"
    status=$?
    end=$(_now)
    duration=$((end - start))

    if [ "$status" -ne 0 ]; then
      green=false
      if [ "$base_status" = "0" ]; then
        regression=true
      fi
    fi

    results=$(jq -c --arg n "$name" --arg c "$cmd" --argjson s "$status" --arg l "$log" --argjson d "$duration" \
      '. + [{name: $n, cmd: $c, status: $s, log: $l, duration_s: $d}]' <<<"$results")
    i=$((i + 1))
  done

  local doc
  doc=$(jq -nc --argjson resolved "$resolved" --argjson results "$results" --argjson green "$green" --arg at "$(_now_iso)" \
    '{resolved: $resolved, results: $results, green: $green, at: $at}')

  if [ "$as_json" -eq 1 ]; then
    printf '%s\n' "$doc"
  else
    jq . <<<"$doc"
  fi

  [ "$green" = "true" ] && return 0
  return 1
}

case "${1:-}" in
  preflight) shift; cmd_preflight "$@" ;;
  resolve)   shift; cmd_resolve "$@" ;;
  baseline)  shift; cmd_baseline "$@" ;;
  post)      shift; cmd_post "$@" ;;
  *)         usage; exit 2 ;;
esac
