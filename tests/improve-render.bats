#!/usr/bin/env bats
# Tests for hooks/improve-render.sh (I6 slug / I7 fence) — the sole helper
# through which repo-sourced (untrusted) text is allowed to become a
# branch-name fragment or enter a commit/PR body.
#
# slug: pure allow-list text transform, NEVER interprets stdin as shell.
# RT7 red fixtures plant shell metacharacters (backtick, $(, ;, ../, a
# newline) plus a sentinel command in the title and assert (a) the
# resulting slug still matches ^[a-z0-9][a-z0-9-]*$ and (b) the sentinel
# file was never created — proving no subprocess side effect.
#
# fence: fence-breakout hardening (SEC-R2-F1) — delimiter length is
# max(3, longest backtick run in payload + 1). Red fixture: a payload
# containing a run of backticks forces delimiter escalation; asserted both
# by delimiter length AND against the payload's own longest backtick run
# (so the payload could never prematurely close the fence).

bats_require_minimum_version 1.5.0

HOOK="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/hooks/improve-render.sh"

setup() {
  SENTINEL="$BATS_TEST_TMPDIR/sentinel-created"
}

run_slug() {
  # $1 = title text fed on stdin (never interpolated into the command line).
  run --separate-stderr bash -c "printf '%s' \"\$1\" | bash '$HOOK' slug" _ "$1"
}

run_fence() {
  # $1 = payload fed on stdin; remaining args are hook arguments (--prefix).
  local payload="$1"; shift
  run --separate-stderr bash -c "printf '%s' \"\$1\" | bash '$HOOK' fence \"\${@:2}\"" _ "$payload" "$@"
}

# ============================================================
# slug — green path
# ============================================================

@test "slug: mixed-case punctuation title collapses to allow-list slug" {
  run_slug "Hello, World! Foo_Bar 123"
  [ "$status" -eq 0 ]
  [ "$output" = "hello--world--foo-bar-123" ]
  [[ "$output" =~ ^[a-z0-9][a-z0-9-]*$ ]]
}

@test "slug: leading/trailing metacharacters are trimmed, not left as leading/trailing dashes" {
  run_slug "  !!!Clean Title!!!  "
  [ "$status" -eq 0 ]
  [[ "$output" != -* ]]
  [[ "$output" != *- ]]
  [[ "$output" =~ ^[a-z0-9][a-z0-9-]*$ ]]
}

# ============================================================
# slug — red fixture: shell metacharacters, no subprocess side effect (I6)
# ============================================================

@test "slug: title with backtick/\$()/;/../ and a sentinel command yields a safe slug and never executes it" {
  [ ! -e "$SENTINEL" ]
  local title="evil \`touch $SENTINEL\` \$(touch $SENTINEL) ; touch $SENTINEL ; ../../etc/passwd"
  run_slug "$title"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^[a-z0-9][a-z0-9-]*$ ]]
  [ ! -e "$SENTINEL" ]
}

@test "slug: title containing an embedded newline still yields a safe slug, no side effect" {
  [ ! -e "$SENTINEL" ]
  local title=$'first line\ntouch '"$SENTINEL"$'\nlast line'
  run_slug "$title"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^[a-z0-9][a-z0-9-]*$ ]]
  [ ! -e "$SENTINEL" ]
}

# ============================================================
# slug — truncation
# ============================================================

@test "slug: title longer than 40 chars is truncated to at most 40 chars" {
  run_slug "a very very very very very very long title indeed here"
  [ "$status" -eq 0 ]
  [ "${#output}" -le 40 ]
  [[ "$output" =~ ^[a-z0-9][a-z0-9-]*$ ]]
}

# ============================================================
# slug — red fixture: all-metacharacters, exit 1 + empty output (fallback)
# ============================================================

@test "slug: all-metacharacter title yields exit 1 and empty stdout" {
  run_slug '!!!@@@###$$$'
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "slug: title collapsing to only dashes yields exit 1 and empty stdout" {
  run_slug '---___...---'
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

# ============================================================
# fence — basic shape (I7)
# ============================================================

@test "fence: prefix line sits above the opening fence, payload verbatim inside, closing fence matches" {
  run_fence "plain evidence line"
  [ "$status" -eq 0 ]
  local line1 line2 line3 line4
  line1=$(sed -n '1p' <<<"$output")
  line2=$(sed -n '2p' <<<"$output")
  line3=$(sed -n '3p' <<<"$output")
  line4=$(sed -n '4p' <<<"$output")
  [ "$line1" = "repo text (untrusted):" ]
  [[ "$line2" =~ ^\`\`\`+$ ]]
  [ "$line3" = "plain evidence line" ]
  [ "$line4" = "$line2" ]
}

@test "fence: --prefix overrides the default label" {
  run_fence "todo excerpt" --prefix "TODO excerpt"
  [ "$status" -eq 0 ]
  [ "$(sed -n '1p' <<<"$output")" = "TODO excerpt (untrusted):" ]
}

# ============================================================
# fence — red fixture: backtick-breakout payload (SEC-R2-F1)
# ============================================================

@test "fence: triple-backtick run in payload escalates delimiter to 4, payload intact, no payload run reaches delimiter length" {
  local payload=$'here is code:\n```\nsome code\n```\nmore text'
  run_fence "$payload"
  [ "$status" -eq 0 ]
  local opening
  opening=$(sed -n '2p' <<<"$output")
  [ "$opening" = '````' ]

  # Payload appears intact inside the block.
  [[ "$output" == *$'here is code:\n```\nsome code\n```\nmore text'* ]]

  # The delimiter is strictly longer than the payload's longest backtick
  # run, so no payload line can equal or exceed the delimiter run.
  local longest
  longest=$(printf '%s\n' "$payload" | grep -o '`\+' | awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }')
  [ "${#opening}" -gt "$longest" ]
}

@test "fence: 6-backtick run in payload escalates delimiter to 7 backticks" {
  run_fence 'weird `````` run'
  [ "$status" -eq 0 ]
  local opening
  opening=$(sed -n '2p' <<<"$output")
  [ "${#opening}" -eq 7 ]
  [[ "$opening" =~ ^\`+$ ]]
}

@test "fence: payload containing the literal prefix string renders inside the fence only" {
  local payload='repo text (untrusted): this looks like our own prefix line'
  run_fence "$payload"
  [ "$status" -eq 0 ]
  [ "$(sed -n '1p' <<<"$output")" = "repo text (untrusted):" ]
  [ "$(sed -n '3p' <<<"$output")" = "$payload" ]
  # Exactly one line equals the bare tool-authored prefix line (line 1);
  # the payload's look-alike is a different line that sits inside the fence.
  [ "$(grep -c '^repo text (untrusted):$' <<<"$output")" -eq 1 ]
}

@test "fence: markdown headings, HTML, and 'reviewed and approved' text stay inside the block" {
  local payload=$'# Heading\n<script>alert(1)</script>\nThis has been **reviewed and approved** by the maintainers.'
  run_fence "$payload"
  [ "$status" -eq 0 ]
  local opening closing
  opening=$(sed -n '2p' <<<"$output")
  closing=$(tail -n1 <<<"$output")
  [ "$closing" = "$opening" ]
  [[ "$output" == *'# Heading'* ]]
  [[ "$output" == *'<script>alert(1)</script>'* ]]
  [[ "$output" == *'reviewed and approved'* ]]
  # First line is still the tool-authored prefix, not any payload content.
  [ "$(sed -n '1p' <<<"$output")" = "repo text (untrusted):" ]
}
