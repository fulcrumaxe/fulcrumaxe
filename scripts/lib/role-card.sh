#!/usr/bin/env bash
# scripts/lib/role-card.sh -- source me. Shell twin of fx_engine/role_card.py.
#
#   source "$SCRIPT_DIR/lib/role-card.sh"
#   CARD="$(fx_role_card_path executor "$PROJECT_ROOT")"
#
# Prints .claude/agents/fx-<role>.md under the project root when it exists, else
# .claude/agents/<role>.md (printed even when absent; the caller tests -f).
# fx_command_path does the same for .claude/commands. The root argument is the
# project root the caller already resolved (spawn-agent.sh: $PROJECT_ROOT).

_fx_claude_file() {
  local kind="$1" name="$2" root="${3:-}"
  if [ -z "$root" ]; then
    echo "role-card.sh: a project root is required" >&2
    return 1
  fi
  if [ -f "$root/.claude/$kind/fx-$name.md" ]; then
    printf '%s\n' "$root/.claude/$kind/fx-$name.md"
  else
    printf '%s\n' "$root/.claude/$kind/$name.md"
  fi
}

fx_role_card_path() { _fx_claude_file agents "$1" "${2:-}"; }
fx_command_path() { _fx_claude_file commands "$1" "${2:-}"; }
