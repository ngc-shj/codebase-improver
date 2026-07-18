#!/bin/bash
# Zero-Claude-token candidate discovery for the codebase-improver skill (C3
# cleanup detectors + C4 coverage source tiers). Read-only on the target
# repo (I5) — every detector only greps/inspects; nothing is written inside
# the repo (tmp usage, if any, goes through mktemp outside the repo).
#
# Subcommands:
#   cleanup --json
#       Runs the cleanup detectors (each self-disables when its tool/pattern
#       is absent, listing itself in skipped_detectors with a reason):
#         lint-autofix     dry-run of the repo's OWN configured linter
#                          (eslint --fix-dry-run / ruff check --diff /
#                          prettier --check / gofmt -l) — only run when the
#                          tool is on PATH AND the repo already configures it
#                          (config-file presence check); never introduces one.
#         todo-stale       inventory of TODO/FIXME comments (grep -rn over
#                          git-tracked source files) with git-blame-derived
#                          age; proposals are removal/annotation candidates
#                          only. TODO text is DATA: never executed, never
#                          eval'd — it may appear in title/evidence as
#                          literal text only.
#         dead-code        only when the repo configures a detector (knip/
#                          ts-prune in package.json, vulture in
#                          pyproject.toml); plus a conservative zero-reference
#                          grep heuristic for exported symbols, risk:"high".
#         type-annotations only when a typechecker is configured (tsconfig
#                          .json / mypy config); proposes annotation-only
#                          candidates from checker output when runnable, else
#                          skipped with a reason.
#   coverage --json
#       Source priority: (1) an existing coverage artifact
#       (coverage/coverage-summary.json, coverage.xml, .coverage) fresher
#       than 7 days; (2) config `coverage_command` output (via
#       improve-state.sh config --json, soft dependency — degrades when
#       absent/erroring); (3) heuristic: source files with no matching test
#       file (framework-detected glob conventions), risk:"heuristic". Never
#       runs any detected command other than the config-supplied
#       coverage_command (tier 2) — no other tier executes anything.
#   surface-check [--base <ref>] [--allow <symbol>]...
#       Public-surface regression check for cleanup diffs (C6, skills/improve/
#       tasks/cleanup.md's "Public-surface check"). Two extractions plus a
#       set comparison over `git diff <base>...HEAD` on non-test files:
#         A = removed exported-declaration symbols
#         B = added exported-declaration symbols
#       Any symbol in A \ B (removed, not identically re-added) that is not
#       named by an `--allow <symbol>` (the class-B dead-code exemption —
#       one --allow per zero-reference-evidenced symbol) FAILS the check:
#       the offending symbols are printed one per line to stderr, exit 1.
#       Clean (A \ B, minus allow-listed, is empty) -> exit 0, silent.
#       --base defaults to the resolved base branch (improve-verify.sh
#       _resolve_base equivalent is NOT reimplemented here — callers pass
#       --base explicitly; omitting it compares against the repo's default
#       upstream tracking branch via `git diff @{u}...HEAD`, falling back to
#       HEAD~1 when no upstream is configured, for standalone/manual use).
#       Recognized exported-declaration patterns (conservative, per detected
#       language; false negatives preferred over false positives):
#         JS/TS   export function NAME / export const NAME / export class NAME
#                 module.exports = { a, b, ... } (member list)
#         Python  def NAME (top-level def lines in the diff)
#         Go      func NAME(...) where NAME starts with an uppercase letter
#         Java/C#/PHP-shaped  public ... NAME(...)
#       Only +/- declaration lines are inspected — never full file content —
#       so this stays cheap and diff-scoped. Non-test files only: paths
#       matching common test-file conventions (test/tests/__tests__/spec,
#       *.test.*, *.spec.*, *_test.*, test_*.py) are excluded from both
#       sides of the diff before extraction.
#
# Output JSON (both subcommands):
#   {task:"cleanup"|"coverage",
#    candidates:[{id, task, detector, title, files:[...], est_lines:<n>,
#                 risk:"low"|"medium"|"high"|"heuristic", score:<n>,
#                 evidence:<one-line>}],
#    skipped_detectors:[{detector, reason}],
#    truncated:<bool>}
#   coverage candidates additionally carry {coverage_pct:<n|null>, module:<path>}.
# Candidates are sorted by score desc; emission capped at 50 with
# truncated:true when the cap cuts entries (never a silent cap).
#
# Candidate id: sha256(task ":" detector ":" primary_file ":" normalized_title)
# truncated to 16 hex chars (normalized_title: lowercased, whitespace
# collapsed) — stable across runs so the ledger (C1) survives re-discovery.
#
# Score = risk_weight * size_penalty * value (deterministic; documented
# weights below — determinism matters more than sophistication):
#   risk_weight:  low=100 medium=60 high=30 heuristic=40
#   size_penalty: 1 / (1 + est_lines/20)   — smaller diffs score higher
#   value:        per-detector constant (lint-autofix=1.0 todo-stale=0.8
#                 dead-code=1.0 type-annotations=0.9 coverage-heuristic=1.0
#                 coverage-artifact=1.0 coverage-config=1.0)
#   score is rounded to the nearest integer for stable, comparable output.
#
# title/evidence are one-line, length-capped (200 chars), with raw newlines
# stripped — they carry repo-sourced TEXT and downstream code MUST treat
# them as untrusted (I6/I7): never eval'd, never used to build a shell
# command, quoted-argument or fenced-block use only.
#
# Read-only invariant (I5): this script never writes inside the target
# repo. Any scratch file goes through mktemp under ${TMPDIR:-/tmp} (outside
# the repo). Enforced by bats: `git status --porcelain` is asserted
# unchanged after every run in the suite.
#
# Known limitation (T-F2): the todo-stale detector's file:line:text parser
# (fed by `grep -HInE`) splits each hit on ':', so a tracked file PATH
# containing a literal ':' is unparseable — the colon(s) in the path would
# be mistaken for the file:line separator and corrupt the extracted
# filename/line-number/text. Such paths are defensively SKIPPED (with a
# one-line note to stderr) rather than mis-parsed; they never crash the
# detector and never produce a corrupt candidate.
#
# Exit codes: 0 success / 1 operational failure / 2 usage error.
# Diagnostics on stderr only; --json output is a single JSON document on
# stdout produced via jq --arg/--argjson (never string interpolation).

set -u

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMPROVE_STATE_CLI="$HOOK_DIR/improve-state.sh"

command -v jq >/dev/null 2>&1 || { echo "improve-prescreen: jq is required" >&2; exit 2; }

MAX_CANDIDATES=50
TODO_MAX_AGE_LOOKUP=1  # git blame is best-effort; failures degrade to age null

usage() {
  cat >&2 <<'EOF'
Usage: improve-prescreen.sh <subcommand>
  cleanup --json                                    discover cleanup candidates (C3)
  coverage --json                                    discover coverage candidates (C4)
  surface-check [--base <ref>] [--allow <symbol>]...  public-surface regression check (C6)
Exit: 0 ok / 1 operational / 2 usage
EOF
}

# ---------------------------------------------------------------------------
# shared helpers
# ---------------------------------------------------------------------------

# One-line, length-capped, newline-stripped text for title/evidence fields
# (I6/I7: repo-sourced text is untrusted data downstream).
_clip_text() {
  local text="$1" max="${2:-200}"
  text="${text//$'\n'/ }"
  text="${text//$'\r'/ }"
  printf '%s' "${text:0:$max}"
}

# Candidate id = sha256(task ":" detector ":" primary_file ":" normalized_title)
# truncated to 16 hex chars. normalized_title: lowercased, whitespace
# collapsed to single spaces.
_candidate_id() {
  local task="$1" detector="$2" primary_file="$3" title="$4"
  local normalized
  normalized=$(printf '%s' "$title" | tr '[:upper:]' '[:lower:]' | tr -s '[:space:]' ' ')
  printf '%s:%s:%s:%s' "$task" "$detector" "$primary_file" "$normalized" \
    | sha256sum | awk '{print substr($1, 1, 16)}'
}

# Deterministic score: risk_weight * size_penalty * value, rounded to the
# nearest integer. $1=risk $2=est_lines $3=value(float, e.g. "1.0")
_score() {
  local risk="$1" est_lines="$2" value="$3"
  local weight
  case "$risk" in
    low) weight=100 ;;
    medium) weight=60 ;;
    high) weight=30 ;;
    heuristic) weight=40 ;;
    *) weight=1 ;;
  esac
  jq -nr --argjson w "$weight" --argjson l "$est_lines" --argjson v "$value" \
    '(($w * (1 / (1 + ($l / 20))) * $v) | round)'
}

# Soft dependency: improve-state.sh config --json, or empty on any failure.
_config_json() {
  [ -x "$IMPROVE_STATE_CLI" ] || return 0
  bash "$IMPROVE_STATE_CLI" config --json 2>/dev/null
}

# Sort candidates by score desc, cap at MAX_CANDIDATES, set truncated flag.
# $1 = task name, $2 = candidates JSON array, $3 = skipped_detectors JSON array
_emit() {
  local task="$1" candidates="$2" skipped="$3"
  local total truncated capped
  total=$(jq 'length' <<<"$candidates")
  if [ "$total" -gt "$MAX_CANDIDATES" ]; then
    truncated=true
  else
    truncated=false
  fi
  capped=$(jq -c --argjson n "$MAX_CANDIDATES" 'sort_by(-.score) | .[0:$n]' <<<"$candidates")

  jq -nc --arg task "$task" --argjson candidates "$capped" \
    --argjson skipped "$skipped" --argjson truncated "$truncated" \
    '{task: $task, candidates: $candidates, skipped_detectors: $skipped, truncated: $truncated}'
}

# ---------------------------------------------------------------------------
# cleanup detectors
# ---------------------------------------------------------------------------

# lint-autofix: dry-run of the repo's OWN configured linter/formatter. Only
# runs a tool that is BOTH on PATH and already configured by the repo (a
# config-file presence check) — never introduces a new tool.
_detect_lint_autofix() {
  local candidates='[]' skipped='[]'
  local found=0

  if [ -f ".eslintrc" ] || [ -f ".eslintrc.json" ] || [ -f ".eslintrc.js" ] || [ -f ".eslintrc.yml" ] \
    || jq -e '.eslintConfig' package.json >/dev/null 2>&1; then
    if command -v eslint >/dev/null 2>&1; then
      found=1
      local out
      out=$(eslint --fix-dry-run . 2>/dev/null)
      if [ -n "$out" ]; then
        local title="eslint --fix-dry-run reports auto-fixable issues"
        local id
        id=$(_candidate_id "cleanup" "lint-autofix" "." "$title")
        local evidence
        evidence=$(_clip_text "eslint --fix-dry-run: $(printf '%s' "$out" | head -n1)")
        local score
        score=$(_score "low" 10 "1.0")
        candidates=$(jq -c --arg id "$id" --arg title "$title" --arg ev "$evidence" --argjson score "$score" \
          '. + [{id: $id, task: "cleanup", detector: "lint-autofix", title: $title, files: ["."], est_lines: 10, risk: "low", score: $score, evidence: $ev}]' \
          <<<"$candidates")
      fi
    else
      skipped=$(jq -c '. + [{detector: "lint-autofix", reason: "eslint configured but not on PATH"}]' <<<"$skipped")
    fi
  fi

  if [ -f "ruff.toml" ] || [ -f ".ruff.toml" ] || grep -ql '^\[tool\.ruff\]' pyproject.toml 2>/dev/null; then
    if command -v ruff >/dev/null 2>&1; then
      found=1
      local out
      out=$(ruff check --diff . 2>/dev/null)
      if [ -n "$out" ]; then
        local title="ruff check --diff reports auto-fixable issues"
        local id
        id=$(_candidate_id "cleanup" "lint-autofix" "." "$title")
        local evidence
        evidence=$(_clip_text "ruff check --diff: $(printf '%s' "$out" | head -n1)")
        local score
        score=$(_score "low" 10 "1.0")
        candidates=$(jq -c --arg id "$id" --arg title "$title" --arg ev "$evidence" --argjson score "$score" \
          '. + [{id: $id, task: "cleanup", detector: "lint-autofix", title: $title, files: ["."], est_lines: 10, risk: "low", score: $score, evidence: $ev}]' \
          <<<"$candidates")
      fi
    else
      skipped=$(jq -c '. + [{detector: "lint-autofix", reason: "ruff configured but not on PATH"}]' <<<"$skipped")
    fi
  fi

  if [ -f ".prettierrc" ] || [ -f ".prettierrc.json" ] || [ -f ".prettierrc.js" ] \
    || jq -e '.prettier' package.json >/dev/null 2>&1; then
    if command -v prettier >/dev/null 2>&1; then
      found=1
      local out
      out=$(prettier --check . 2>/dev/null)
      if [ -n "$out" ]; then
        local title="prettier --check reports formatting issues"
        local id
        id=$(_candidate_id "cleanup" "lint-autofix" "." "$title")
        local evidence
        evidence=$(_clip_text "prettier --check: $(printf '%s' "$out" | head -n1)")
        local score
        score=$(_score "low" 10 "1.0")
        candidates=$(jq -c --arg id "$id" --arg title "$title" --arg ev "$evidence" --argjson score "$score" \
          '. + [{id: $id, task: "cleanup", detector: "lint-autofix", title: $title, files: ["."], est_lines: 10, risk: "low", score: $score, evidence: $ev}]' \
          <<<"$candidates")
      fi
    else
      skipped=$(jq -c '. + [{detector: "lint-autofix", reason: "prettier configured but not on PATH"}]' <<<"$skipped")
    fi
  fi

  if [ -f ".gofmt" ] || [ -f "go.mod" ]; then
    if command -v gofmt >/dev/null 2>&1; then
      found=1
      local out
      out=$(gofmt -l . 2>/dev/null)
      if [ -n "$out" ]; then
        local title="gofmt reports unformatted files"
        local id
        id=$(_candidate_id "cleanup" "lint-autofix" "." "$title")
        local evidence
        evidence=$(_clip_text "gofmt -l: $(printf '%s' "$out" | head -n1)")
        local score
        score=$(_score "low" 10 "1.0")
        candidates=$(jq -c --arg id "$id" --arg title "$title" --arg ev "$evidence" --argjson score "$score" \
          '. + [{id: $id, task: "cleanup", detector: "lint-autofix", title: $title, files: ["."], est_lines: 10, risk: "low", score: $score, evidence: $ev}]' \
          <<<"$candidates")
      fi
    else
      skipped=$(jq -c '. + [{detector: "lint-autofix", reason: "go.mod present but gofmt not on PATH"}]' <<<"$skipped")
    fi
  fi

  if [ "$found" -eq 0 ]; then
    local already_skipped
    already_skipped=$(jq 'length' <<<"$skipped")
    if [ "$already_skipped" -eq 0 ]; then
      skipped=$(jq -c '. + [{detector: "lint-autofix", reason: "no configured linter/formatter found"}]' <<<"$skipped")
    fi
  fi

  jq -nc --argjson c "$candidates" --argjson s "$skipped" '{candidates: $c, skipped: $s}'
}

# todo-stale: inventory TODO/FIXME comments over git-tracked source files
# with git-blame-derived age. TODO text is DATA — never executed/eval'd; it
# reaches title/evidence as literal clipped text only.
_detect_todo_stale() {
  local candidates='[]' skipped='[]'

  local files
  files=$(git ls-files 2>/dev/null | grep -vE '(^|/)\.git/' || true)
  if [ -z "$files" ]; then
    skipped=$(jq -c '. + [{detector: "todo-stale", reason: "no git-tracked files"}]' <<<"$skipped")
    jq -nc --argjson c "$candidates" --argjson s "$skipped" '{candidates: $c, skipped: $s}'
    return 0
  fi

  local hits
  # grep -H forces the file:line: prefix even when only one file matches —
  # the parser below depends on it. Per-file invocation (not xargs) keeps
  # the argv handling trivially safe for arbitrary tracked paths.
  #
  # T-F2: a path containing ':' is unparseable by the file:line:text split
  # below (the colon(s) in the path would be mistaken for the separator) —
  # such paths are skipped defensively, with a note to stderr, rather than
  # fed to grep and mis-parsed.
  hits=$(printf '%s\n' "$files" | while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in
      *:*)
        echo "improve-prescreen: todo-stale: skipping path containing ':' (unparseable): $f" >&2
        continue
        ;;
    esac
    [ -f "$f" ] && grep -HInE 'TODO|FIXME' -- "$f" 2>/dev/null
  done || true)
  if [ -z "$hits" ]; then
    skipped=$(jq -c '. + [{detector: "todo-stale", reason: "no TODO/FIXME comments found"}]' <<<"$skipped")
    jq -nc --argjson c "$candidates" --argjson s "$skipped" '{candidates: $c, skipped: $s}'
    return 0
  fi

  local line file lineno text
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    file="${line%%:*}"
    line="${line#*:}"
    lineno="${line%%:*}"
    text="${line#*:}"

    local age="null"
    if [ "$TODO_MAX_AGE_LOOKUP" -eq 1 ]; then
      local blame_date
      blame_date=$(git log -1 --format=%ct -L "${lineno},${lineno}:${file}" 2>/dev/null | head -n1)
      if [[ "$blame_date" =~ ^[0-9]+$ ]]; then
        local now
        now=$(date +%s)
        age=$(( (now - blame_date) / 86400 ))
      fi
    fi

    local title
    title=$(_clip_text "stale TODO in ${file}:${lineno}: $(printf '%s' "$text" | sed -E 's/^[[:space:]]*(\/\/|#|\*)+[[:space:]]*//')")
    local evidence
    evidence=$(_clip_text "${file}:${lineno}: ${text}")
    local id
    id=$(_candidate_id "cleanup" "todo-stale" "$file" "$title")
    local age_arg
    age_arg=$([ "$age" = "null" ] && echo null || echo "$age")
    local score
    score=$(_score "low" 1 "0.8")

    candidates=$(jq -c --arg id "$id" --arg title "$title" --arg ev "$evidence" \
      --arg file "$file" --argjson score "$score" --argjson age "$age_arg" \
      '. + [{id: $id, task: "cleanup", detector: "todo-stale", title: $title, files: [$file], est_lines: 1, risk: "low", score: $score, evidence: $ev, age_days: $age}]' \
      <<<"$candidates")
  done <<<"$hits"

  jq -nc --argjson c "$candidates" --argjson s "$skipped" '{candidates: $c, skipped: $s}'
}

# dead-code: only when the repo configures a detector (knip/ts-prune in
# package.json, vulture in pyproject.toml); plus a conservative
# zero-reference grep heuristic for exported symbols (risk:"high").
_detect_dead_code() {
  local candidates='[]' skipped='[]'
  local configured=0

  if [ -f package.json ] && jq -e '.devDependencies.knip // .dependencies.knip // .devDependencies["ts-prune"] // .dependencies["ts-prune"]' package.json >/dev/null 2>&1; then
    configured=1
    if command -v knip >/dev/null 2>&1 || command -v ts-prune >/dev/null 2>&1; then
      : # tool-backed run intentionally left as a v1 no-op beyond presence detection —
        # heuristic below still runs and is clearly conservative.
      :
    else
      skipped=$(jq -c '. + [{detector: "dead-code", reason: "knip/ts-prune configured but not on PATH"}]' <<<"$skipped")
    fi
  fi

  if [ -f pyproject.toml ] && grep -ql '^\[tool\.vulture\]' pyproject.toml 2>/dev/null; then
    configured=1
    if ! command -v vulture >/dev/null 2>&1; then
      skipped=$(jq -c '. + [{detector: "dead-code", reason: "vulture configured but not on PATH"}]' <<<"$skipped")
    fi
  fi

  # Conservative zero-reference heuristic: exported JS/TS function/const
  # symbols referenced nowhere else in tracked source. Deliberately narrow
  # (single declaration pattern, whole-repo grep) — false negatives over
  # false positives.
  local files
  files=$(git ls-files 2>/dev/null | grep -E '\.(js|ts|mjs|cjs)$' || true)
  if [ -n "$files" ]; then
    local decl_hits
    decl_hits=$(printf '%s\n' "$files" | while IFS= read -r f; do
      [ -n "$f" ] && [ -f "$f" ] && grep -HInE '^export (function|const) [A-Za-z_][A-Za-z0-9_]*' -- "$f" 2>/dev/null
    done || true)
    local file lineno rest symbol
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      file="${line%%:*}"
      line="${line#*:}"
      lineno="${line%%:*}"
      rest="${line#*:}"
      symbol=$(printf '%s' "$rest" | sed -E 's/^export (function|const) ([A-Za-z_][A-Za-z0-9_]*).*/\2/')
      [ -n "$symbol" ] || continue

      local refs
      refs=$(printf '%s\n' "$files" | while IFS= read -r f; do
        [ -n "$f" ] && [ -f "$f" ] && grep -HIn -- "$symbol" "$f" 2>/dev/null
      done | awk -v self="${file}:${lineno}:" 'index($0, self) != 1' || true)
      local refcount
      refcount=$(printf '%s\n' "$refs" | grep -c . || true)
      if [ -z "$refs" ] || [ "$refcount" -eq 0 ]; then
        local title
        title=$(_clip_text "exported symbol '${symbol}' has no references in tracked source (${file}:${lineno})")
        local evidence
        evidence=$(_clip_text "zero-reference grep: no hits for '${symbol}' outside its declaration")
        local id
        id=$(_candidate_id "cleanup" "dead-code" "$file" "$title")
        local score
        score=$(_score "high" 5 "1.0")
        candidates=$(jq -c --arg id "$id" --arg title "$title" --arg ev "$evidence" --arg file "$file" --argjson score "$score" \
          '. + [{id: $id, task: "cleanup", detector: "dead-code", title: $title, files: [$file], est_lines: 5, risk: "high", score: $score, evidence: $ev}]' \
          <<<"$candidates")
      fi
    done <<<"$decl_hits"
  fi

  if [ "$configured" -eq 0 ]; then
    local candidate_count already_skipped
    candidate_count=$(jq 'length' <<<"$candidates")
    already_skipped=$(jq 'length' <<<"$skipped")
    if [ "$candidate_count" -eq 0 ] && [ "$already_skipped" -eq 0 ]; then
      skipped=$(jq -c '. + [{detector: "dead-code", reason: "no dead-code detector configured and heuristic found nothing"}]' <<<"$skipped")
    fi
  fi

  jq -nc --argjson c "$candidates" --argjson s "$skipped" '{candidates: $c, skipped: $s}'
}

# type-annotations: only when a typechecker is configured (tsconfig.json /
# mypy config); proposes annotation-only candidates from checker output
# when runnable, else skips with a reason.
_detect_type_annotations() {
  local candidates='[]' skipped='[]'

  if [ -f tsconfig.json ]; then
    if command -v tsc >/dev/null 2>&1; then
      local out
      out=$(tsc --noEmit --strict 2>/dev/null | grep -i 'implicitly has an .any. type' || true)
      if [ -n "$out" ]; then
        local first_line file
        first_line=$(printf '%s\n' "$out" | head -n1)
        file=$(printf '%s' "$first_line" | cut -d'(' -f1)
        [ -n "$file" ] || file="."
        local title
        title=$(_clip_text "tsc reports missing type annotations")
        local evidence
        evidence=$(_clip_text "tsc --noEmit --strict: $first_line")
        local id
        id=$(_candidate_id "cleanup" "type-annotations" "$file" "$title")
        local score
        score=$(_score "low" 5 "0.9")
        candidates=$(jq -c --arg id "$id" --arg title "$title" --arg ev "$evidence" --arg file "$file" --argjson score "$score" \
          '. + [{id: $id, task: "cleanup", detector: "type-annotations", title: $title, files: [$file], est_lines: 5, risk: "low", score: $score, evidence: $ev}]' \
          <<<"$candidates")
      fi
    else
      skipped=$(jq -c '. + [{detector: "type-annotations", reason: "tsconfig.json present but tsc not on PATH"}]' <<<"$skipped")
    fi
  elif [ -f mypy.ini ] || [ -f setup.cfg ] && grep -ql '^\[mypy\]' setup.cfg 2>/dev/null || grep -ql '^\[tool\.mypy\]' pyproject.toml 2>/dev/null; then
    if command -v mypy >/dev/null 2>&1; then
      local out
      out=$(mypy . 2>/dev/null | grep -i 'missing type annotation' || true)
      if [ -n "$out" ]; then
        local first_line file
        first_line=$(printf '%s\n' "$out" | head -n1)
        file=$(printf '%s' "$first_line" | cut -d':' -f1)
        [ -n "$file" ] || file="."
        local title
        title=$(_clip_text "mypy reports missing type annotations")
        local evidence
        evidence=$(_clip_text "mypy: $first_line")
        local id
        id=$(_candidate_id "cleanup" "type-annotations" "$file" "$title")
        local score
        score=$(_score "low" 5 "0.9")
        candidates=$(jq -c --arg id "$id" --arg title "$title" --arg ev "$evidence" --arg file "$file" --argjson score "$score" \
          '. + [{id: $id, task: "cleanup", detector: "type-annotations", title: $title, files: [$file], est_lines: 5, risk: "low", score: $score, evidence: $ev}]' \
          <<<"$candidates")
      fi
    else
      skipped=$(jq -c '. + [{detector: "type-annotations", reason: "mypy configured but not on PATH"}]' <<<"$skipped")
    fi
  else
    skipped=$(jq -c '. + [{detector: "type-annotations", reason: "no typechecker configured (tsconfig.json/mypy)"}]' <<<"$skipped")
  fi

  jq -nc --argjson c "$candidates" --argjson s "$skipped" '{candidates: $c, skipped: $s}'
}

cmd_cleanup() {
  local as_json=0
  case "${1:-}" in
    --json) as_json=1 ;;
    "") ;;
    *) echo "improve-prescreen: unknown cleanup argument: $1" >&2; return 2 ;;
  esac

  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
    echo "improve-prescreen: not inside a git work tree" >&2
    return 1
  }

  local candidates='[]' skipped='[]' result

  result=$(_detect_lint_autofix)
  candidates=$(jq -c --argjson a "$candidates" --argjson b "$(jq -c '.candidates' <<<"$result")" -n '$a + $b')
  skipped=$(jq -c --argjson a "$skipped" --argjson b "$(jq -c '.skipped' <<<"$result")" -n '$a + $b')

  result=$(_detect_todo_stale)
  candidates=$(jq -c --argjson a "$candidates" --argjson b "$(jq -c '.candidates' <<<"$result")" -n '$a + $b')
  skipped=$(jq -c --argjson a "$skipped" --argjson b "$(jq -c '.skipped' <<<"$result")" -n '$a + $b')

  result=$(_detect_dead_code)
  candidates=$(jq -c --argjson a "$candidates" --argjson b "$(jq -c '.candidates' <<<"$result")" -n '$a + $b')
  skipped=$(jq -c --argjson a "$skipped" --argjson b "$(jq -c '.skipped' <<<"$result")" -n '$a + $b')

  result=$(_detect_type_annotations)
  candidates=$(jq -c --argjson a "$candidates" --argjson b "$(jq -c '.candidates' <<<"$result")" -n '$a + $b')
  skipped=$(jq -c --argjson a "$skipped" --argjson b "$(jq -c '.skipped' <<<"$result")" -n '$a + $b')

  local doc
  doc=$(_emit "cleanup" "$candidates" "$skipped")

  if [ "$as_json" -eq 1 ]; then
    printf '%s\n' "$doc"
  else
    jq . <<<"$doc"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# coverage source tiers
# ---------------------------------------------------------------------------

# Tier 1: existing coverage artifact fresher than 7 days.
_coverage_tier_artifact() {
  local artifact="" mtime now age_days
  for candidate in coverage/coverage-summary.json coverage.xml .coverage; do
    if [ -f "$candidate" ]; then
      artifact="$candidate"
      break
    fi
  done
  [ -n "$artifact" ] || return 1

  mtime=$(stat -c %Y "$artifact" 2>/dev/null || stat -f %m "$artifact" 2>/dev/null)
  [ -n "$mtime" ] || return 1
  now=$(date +%s)
  age_days=$(( (now - mtime) / 86400 ))
  [ "$age_days" -le 7 ] || return 1

  local candidates='[]'
  if [ "$artifact" = "coverage/coverage-summary.json" ] && jq -e . "$artifact" >/dev/null 2>&1; then
    local module pct
    while IFS= read -r module; do
      [ -n "$module" ] && [ "$module" != "total" ] || continue
      pct=$(jq -r --arg m "$module" '.[$m].lines.pct // empty' "$artifact" 2>/dev/null)
      [ -n "$pct" ] || continue
      local pct_int
      pct_int=$(jq -nr --argjson p "$pct" '$p | floor')
      if [ "$pct_int" -lt 80 ]; then
        local title
        title=$(_clip_text "module ${module} has low coverage (${pct_int}%)")
        local evidence
        evidence=$(_clip_text "coverage/coverage-summary.json: ${module} lines.pct=${pct_int}")
        local id
        id=$(_candidate_id "coverage" "coverage-artifact" "$module" "$title")
        local score
        score=$(_score "low" 20 "1.0")
        candidates=$(jq -c --arg id "$id" --arg title "$title" --arg ev "$evidence" --arg mod "$module" \
          --argjson score "$score" --argjson pct "$pct_int" \
          '. + [{id: $id, task: "coverage", detector: "coverage-artifact", title: $title, files: [$mod], est_lines: 20, risk: "low", score: $score, evidence: $ev, coverage_pct: $pct, module: $mod}]' \
          <<<"$candidates")
      fi
    done < <(jq -r 'keys[]' "$artifact" 2>/dev/null)
  fi

  jq -nc --argjson c "$candidates" '{candidates: $c}'
}

# Tier 2: config coverage_command output (soft dependency). The ONLY tier
# that runs a detected/configured command — never any other auto-detected
# tool.
_coverage_tier_config() {
  local cfg cmd
  cfg=$(_config_json)
  [ -n "$cfg" ] || return 1
  cmd=$(jq -r '.coverage_command // empty' <<<"$cfg" 2>/dev/null)
  [ -n "$cmd" ] || return 1

  local out
  out=$(bash -c "$cmd" 2>/dev/null) || true
  [ -n "$out" ] || return 1

  local candidates='[]'
  local line module pct_int
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    module=$(printf '%s' "$line" | awk -F'[:\t ]+' '{print $1}')
    pct_int=$(printf '%s' "$line" | grep -oE '[0-9]+' | head -n1)
    [ -n "$module" ] && [ -n "$pct_int" ] || continue
    if [ "$pct_int" -lt 80 ]; then
      local title
      title=$(_clip_text "module ${module} has low coverage per coverage_command (${pct_int}%)")
      local evidence
      evidence=$(_clip_text "coverage_command output: ${line}")
      local id
      id=$(_candidate_id "coverage" "coverage-config" "$module" "$title")
      local score
      score=$(_score "low" 20 "1.0")
      candidates=$(jq -c --arg id "$id" --arg title "$title" --arg ev "$evidence" --arg mod "$module" \
        --argjson score "$score" --argjson pct "$pct_int" \
        '. + [{id: $id, task: "coverage", detector: "coverage-config", title: $title, files: [$mod], est_lines: 20, risk: "low", score: $score, evidence: $ev, coverage_pct: $pct, module: $mod}]' \
        <<<"$candidates")
    fi
  done <<<"$out"

  local count
  count=$(jq 'length' <<<"$candidates")
  [ "$count" -gt 0 ] || return 1
  jq -nc --argjson c "$candidates" '{candidates: $c}'
}

# Tier 3: heuristic — source files with no matching test file
# (framework-detected glob conventions), risk:"heuristic". Never runs
# anything.
_coverage_tier_heuristic() {
  local files candidates='[]'
  files=$(git ls-files 2>/dev/null | grep -E '\.(js|ts|jsx|tsx|py|go)$' \
    | grep -vE '(^|/)(test|tests|__tests__|spec)(/|_|\.)|\.(test|spec)\.|_test\.' || true)
  [ -n "$files" ] || return 1

  local file base dir has_test test_candidates
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    base="${file##*/}"
    base="${base%.*}"
    dir="${file%/*}"
    [ "$dir" = "$file" ] && dir="."

    case "$file" in
      *.py) test_candidates="test_${base}.py ${base}_test.py tests/test_${base}.py" ;;
      *.go) test_candidates="${base}_test.go" ;;
      *) test_candidates="${base}.test.js ${base}.test.ts ${base}.spec.js ${base}.spec.ts __tests__/${base}.test.js ${dir}/__tests__/${base}.test.ts" ;;
    esac

    has_test=0
    local tc
    for tc in $test_candidates; do
      if git ls-files 2>/dev/null | grep -qF "$tc"; then
        has_test=1
        break
      fi
    done

    if [ "$has_test" -eq 0 ]; then
      local title
      title=$(_clip_text "source file ${file} has no matching test file")
      local evidence
      evidence=$(_clip_text "heuristic: no test file matched for ${file} (tried: ${test_candidates})")
      local id
      id=$(_candidate_id "coverage" "coverage-heuristic" "$file" "$title")
      local score
      score=$(_score "heuristic" 20 "1.0")
      candidates=$(jq -c --arg id "$id" --arg title "$title" --arg ev "$evidence" --arg file "$file" --argjson score "$score" \
        '. + [{id: $id, task: "coverage", detector: "coverage-heuristic", title: $title, files: [$file], est_lines: 20, risk: "heuristic", score: $score, evidence: $ev, coverage_pct: null, module: $file}]' \
        <<<"$candidates")
    fi
  done <<<"$files"

  local count
  count=$(jq 'length' <<<"$candidates")
  [ "$count" -gt 0 ] || return 1
  jq -nc --argjson c "$candidates" '{candidates: $c}'
}

cmd_coverage() {
  local as_json=0
  case "${1:-}" in
    --json) as_json=1 ;;
    "") ;;
    *) echo "improve-prescreen: unknown coverage argument: $1" >&2; return 2 ;;
  esac

  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
    echo "improve-prescreen: not inside a git work tree" >&2
    return 1
  }

  local candidates='[]' skipped='[]' result source_used=""

  if result=$(_coverage_tier_artifact) && [ "$(jq 'length' <<<"$(jq -c '.candidates' <<<"$result")")" -gt 0 ]; then
    candidates=$(jq -c '.candidates' <<<"$result")
    source_used="artifact"
  elif result=$(_coverage_tier_config); then
    candidates=$(jq -c '.candidates' <<<"$result")
    source_used="config"
  elif result=$(_coverage_tier_heuristic); then
    candidates=$(jq -c '.candidates' <<<"$result")
    source_used="heuristic"
  else
    skipped=$(jq -c '. + [{detector: "coverage", reason: "no coverage artifact, coverage_command, or untested source files found"}]' <<<"$skipped")
  fi

  local doc
  doc=$(_emit "coverage" "$candidates" "$skipped")

  if [ "$as_json" -eq 1 ]; then
    printf '%s\n' "$doc"
  else
    jq . <<<"$doc"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# surface-check (C6 public-surface check)
# ---------------------------------------------------------------------------

# Test-file path exclusion, mirroring the coverage heuristic tier's
# convention (test/tests/__tests__/spec dirs, *.test.*/*.spec.*/*_test.*,
# test_*.py).
_is_test_path() {
  case "$1" in
    */test/*|*/tests/*|*/__tests__/*|*/spec/*|test/*|tests/*|__tests__/*|spec/*) return 0 ;;
  esac
  case "$1" in
    *.test.*|*.spec.*|*_test.*|test_*.py) return 0 ;;
  esac
  return 1
}

# Extract exported-declaration SYMBOL NAMES from one side's +/- diff lines
# (already filtered to the given prefix char by the caller). Conservative,
# per-language patterns (documented in the header): a line that matches
# none of them contributes nothing — false negatives over false positives.
# $1 = newline-separated diff lines (with their leading +/- still attached)
_extract_surface_symbols() {
  local lines="$1" line sym
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    # Strip the leading +/- marker for pattern matching below.
    local body="${line:1}"

    # JS/TS: export function NAME / export const NAME / export class NAME
    sym=$(printf '%s\n' "$body" | sed -nE 's/^[[:space:]]*export[[:space:]]+(function|const|class)[[:space:]]+([A-Za-z_$][A-Za-z0-9_$]*).*/\2/p')
    [ -n "$sym" ] && printf '%s\n' "$sym"

    # JS/TS: module.exports = { a, b, ... } — member list.
    case "$body" in
      *module.exports*)
        printf '%s\n' "$body" | grep -oE '\{[^}]*\}' | tr -d '{}' | tr ',' '\n' \
          | sed -E 's/^[[:space:]]+|[[:space:]]+$//g' | sed -E 's/:.*//' \
          | grep -E '^[A-Za-z_$][A-Za-z0-9_$]*$' || true
        ;;
    esac

    # Python: top-level def NAME(...)
    sym=$(printf '%s\n' "$body" | sed -nE 's/^[[:space:]]*def[[:space:]]+([A-Za-z_][A-Za-z0-9_]*).*/\1/p')
    [ -n "$sym" ] && printf '%s\n' "$sym"

    # Go: func NAME(...) where NAME starts uppercase (exported).
    sym=$(printf '%s\n' "$body" | sed -nE 's/^[[:space:]]*func[[:space:]]+([A-Z][A-Za-z0-9_]*)\(.*/\1/p')
    [ -n "$sym" ] && printf '%s\n' "$sym"

    # Java/C#/PHP-shaped: public ... NAME(...)
    sym=$(printf '%s\n' "$body" | sed -nE 's/^[[:space:]]*public[^(]*[[:space:]]([A-Za-z_][A-Za-z0-9_]*)\(.*/\1/p')
    [ -n "$sym" ] && printf '%s\n' "$sym"
  done <<<"$lines"
}

cmd_surface_check() {
  local base="" allow=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --base)
        [ $# -ge 2 ] || { echo "improve-prescreen: --base needs a ref" >&2; return 2; }
        base="$2"; shift 2 ;;
      --allow)
        [ $# -ge 2 ] || { echo "improve-prescreen: --allow needs a symbol" >&2; return 2; }
        allow+=("$2"); shift 2 ;;
      *) echo "improve-prescreen: unknown surface-check argument: $1" >&2; return 2 ;;
    esac
  done

  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
    # exit 2 (run error), NOT 1: exit 1 is reserved for "removed public
    # symbol found" (a real surface regression the caller declines on).
    # A check that could not run must not read as a clean-or-regression
    # verdict (F3).
    echo "improve-prescreen: not inside a git work tree" >&2
    return 2
  }

  local range
  if [ -n "$base" ]; then
    range="${base}...HEAD"
  elif git rev-parse -q --verify '@{u}' >/dev/null 2>&1; then
    range='@{u}...HEAD'
  else
    range='HEAD~1...HEAD'
  fi

  local files
  files=$(git diff --name-only "$range" -- . 2>/dev/null) || {
    # exit 2 (run error), not 1: a failed git-diff means the check could not
    # run — it is not a clean pass and not a surface regression (F3 class).
    echo "improve-prescreen: surface-check: git diff --name-only failed for range $range" >&2
    return 2
  }

  local non_test_files="" f
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    _is_test_path "$f" && continue
    non_test_files="${non_test_files}${f}"$'\n'
  done <<<"$files"

  local removed_syms='' added_syms=''
  if [ -n "$non_test_files" ]; then
    # Read into an array and pass each path quoted (SEC-F3): the previous
    # unquoted `$(...)` word-split/globbed the file list, so any
    # repo-controlled path containing a space (or a glob metacharacter) was
    # silently dropped or mangled, letting a removed export in that file
    # slip past the diff entirely.
    local -a _files=()
    while IFS= read -r f; do
      [ -n "$f" ] && _files+=("$f")
    done <<<"$non_test_files"

    local diff_lines=""
    if [ "${#_files[@]}" -gt 0 ]; then
      diff_lines=$(git diff "$range" -- "${_files[@]}" 2>/dev/null) || diff_lines=""
    fi

    local removed_lines added_lines
    removed_lines=$(printf '%s\n' "$diff_lines" | grep -E '^-' | grep -vE '^---' || true)
    added_lines=$(printf '%s\n' "$diff_lines" | grep -E '^\+' | grep -vE '^\+\+\+' || true)

    removed_syms=$(_extract_surface_symbols "$removed_lines" | sort -u)
    added_syms=$(_extract_surface_symbols "$added_lines" | sort -u)
  fi

  local missing sym allowed
  missing=""
  while IFS= read -r sym; do
    [ -n "$sym" ] || continue
    if grep -qxF "$sym" <<<"$added_syms" 2>/dev/null; then
      continue
    fi
    allowed=0
    local a
    for a in "${allow[@]:-}"; do
      [ -n "$a" ] && [ "$a" = "$sym" ] && { allowed=1; break; }
    done
    [ "$allowed" -eq 1 ] && continue
    missing="${missing}${sym}"$'\n'
  done <<<"$removed_syms"

  if [ -n "$missing" ]; then
    echo "improve-prescreen: surface-check: removed public symbol(s) not re-added (and not --allow-listed):" >&2
    printf '%s\n' "$missing" | while IFS= read -r sym; do
      [ -n "$sym" ] && echo "  $sym" >&2
    done
    return 1
  fi

  return 0
}

case "${1:-}" in
  cleanup)       shift; cmd_cleanup "$@" ;;
  coverage)      shift; cmd_coverage "$@" ;;
  surface-check) shift; cmd_surface_check "$@" ;;
  *)             usage; exit 2 ;;
esac
