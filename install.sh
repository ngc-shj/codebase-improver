#!/bin/bash
# Installer for the codebase-improver skill (C9).
#
# Copies skills/improve/ and hooks/improve-*.sh into ~/.claude/, scoped
# strictly to this component's own names (rm-then-copy for the skill
# directory; add-then-prune for the hooks, so a hook renamed/removed
# upstream does not linger as a stale file). Never touches settings.json —
# this repo's hooks are not auto-registered; suggested
# `permissions.allow` entries are printed instead (SC5). Idempotent:
# re-running produces the same installed state.
#
# Usage:
#   ./install.sh              install (or update) this skill
#   ./install.sh --uninstall  remove exactly what --install would have put in place
#   ./install.sh --help       this message
#
# Exit: 0 success / 1 operational failure (e.g. jq missing)

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CLAUDE_DIR="$HOME/.claude"

usage() {
  cat <<'EOF'
Usage: install.sh [--uninstall|--help]
  (no args)     Install/update the improve skill and its hooks under ~/.claude/
  --uninstall   Remove exactly what --install put in place: the skill directory
                 and the improve-*.sh hooks (state and config are user data and
                 are left in place; see README)
  --help        Show this message
EOF
}

install_skill() {
  if [ ! -d "$SCRIPT_DIR/skills/improve" ]; then
    echo "install.sh: skills/improve not found next to this script" >&2
    return 1
  fi
  mkdir -p "$CLAUDE_DIR/skills"
  rm -rf "$CLAUDE_DIR/skills/improve"
  cp -r "$SCRIPT_DIR/skills/improve" "$CLAUDE_DIR/skills/improve"
  echo "  Installed skill: improve"
}

install_hooks() {
  if [ ! -d "$SCRIPT_DIR/hooks" ]; then
    echo "install.sh: hooks/ not found next to this script" >&2
    return 1
  fi
  mkdir -p "$CLAUDE_DIR/hooks"

  # Prune stale improve-*.sh hooks in the live dir that no longer exist in
  # source, so a renamed/removed hook does not linger as a dead file.
  for live_hook in "$CLAUDE_DIR/hooks"/improve-*.sh; do
    [ -e "$live_hook" ] || continue
    if [ ! -f "$SCRIPT_DIR/hooks/$(basename "$live_hook")" ]; then
      rm -f "$live_hook"
      echo "  Removed stale hook: $(basename "$live_hook")"
    fi
  done

  local installed_any=0
  for hook_file in "$SCRIPT_DIR"/hooks/improve-*.sh; do
    [ -e "$hook_file" ] || continue
    hook_name="$(basename "$hook_file")"
    cp "$hook_file" "$CLAUDE_DIR/hooks/$hook_name"
    chmod +x "$CLAUDE_DIR/hooks/$hook_name"
    echo "  Installed hook: $hook_name"
    installed_any=1
  done
  if [ "$installed_any" -eq 0 ]; then
    echo "install.sh: no hooks/improve-*.sh found next to this script" >&2
    return 1
  fi
}

print_permission_hints() {
  cat <<'EOF'

This installer does NOT modify settings.json. To let these hooks run without
a permission prompt each time, add entries like the following to your
~/.claude/settings.json (or settings.local.json) under permissions.allow:

  "Bash(bash ~/.claude/hooks/improve-state.sh:*)",
  "Bash(bash ~/.claude/hooks/improve-verify.sh:*)",
  "Bash(bash ~/.claude/hooks/improve-prescreen.sh:*)",
  "Bash(bash ~/.claude/hooks/improve-rollback.sh:*)",
  "Bash(bash ~/.claude/hooks/improve-render.sh:*)"

EOF
}

do_install() {
  command -v jq >/dev/null 2>&1 || {
    echo "install.sh: jq is required (used by the improve hooks) but is not on PATH" >&2
    return 1
  }

  echo "Installing codebase-improver skill..."
  install_skill || return 1
  install_hooks || return 1

  mkdir -p -m 0700 "$CLAUDE_DIR/state"
  echo "  Ensured state directory: $CLAUDE_DIR/state (0700)"

  if [ ! -f "$CLAUDE_DIR/improve.config.json" ]; then
    if [ -f "$SCRIPT_DIR/improve.config.json.example" ]; then
      cp "$SCRIPT_DIR/improve.config.json.example" "$CLAUDE_DIR/improve.config.json"
      echo "  Installed default config: $CLAUDE_DIR/improve.config.json (edit to enable repos)"
    fi
  else
    echo "  Config already present: $CLAUDE_DIR/improve.config.json (left untouched)"
  fi

  print_permission_hints
  echo "Done."
}

do_uninstall() {
  echo "Uninstalling codebase-improver skill..."
  rm -rf "$CLAUDE_DIR/skills/improve"
  echo "  Removed skill: improve"

  if [ -d "$SCRIPT_DIR/hooks" ]; then
    for hook_file in "$SCRIPT_DIR"/hooks/improve-*.sh; do
      [ -e "$hook_file" ] || continue
      hook_name="$(basename "$hook_file")"
      rm -f "$CLAUDE_DIR/hooks/$hook_name"
      echo "  Removed hook: $hook_name"
    done
  fi

  # State directory and config are user data — never removed automatically.
  echo "  Left in place (user data, remove manually if desired):"
  echo "    $CLAUDE_DIR/state/improve.json"
  echo "    $CLAUDE_DIR/improve.config.json"
  echo "Done."
}

case "${1:-}" in
  --uninstall) do_uninstall ;;
  --help|-h)   usage ;;
  "")          do_install ;;
  *)           echo "install.sh: unknown argument: $1" >&2; usage; exit 1 ;;
esac
