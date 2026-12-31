#!/usr/bin/env bash
# tests/test_selfheal_dial.sh — scripts/lib/selfheal-dial.sh: whether the start
# of the day may install the sandbox hook. The dial module is a stand-in; no
# real dial state is read.
#
# Run: bash tests/test_selfheal_dial.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/selfheal-dial.sh
source "$REPO_ROOT/scripts/lib/selfheal-dial.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/engine/fx_engine" "$WORK/empty"
: >"$WORK/engine/fx_engine/__init__.py"

PASS=0 FAIL=0
expect() { # <label> <wanted 0|1> <config text, - for no file> <engine dir>
  local cfg="$WORK/config.json" got=0
  rm -f "$cfg"
  [ "$3" = - ] || printf '%s' "$3" >"$cfg"
  selfheal_sandbox_install_ok "$cfg" "$4" || got=1
  if [ "$got" = "$2" ]; then echo "  PASS: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1 (got $got)"; FAIL=$((FAIL + 1)); fi
}
dial() { printf 'def check(name, level):\n    %s\n' "$1" >"$WORK/engine/fx_engine/dial_registry.py"; }

ON='{"gates": {"sandbox_install_asks_dial": true}}'
dial 'return (False, "no")'
expect "no config file: installs" 0 - "$WORK/engine"
expect "setting absent: installs" 0 '{"gates": {}}' "$WORK/engine"
expect "setting not exactly true: installs" 0 '{"gates": {"sandbox_install_asks_dial": "true"}}' "$WORK/engine"
expect "set, dial refuses: does not install" 1 "$ON" "$WORK/engine"
dial 'return (name == "sandbox.modify" and level == 5, "")'
expect "set, dial at act: installs" 0 "$ON" "$WORK/engine"
dial 'raise RuntimeError("broken")'
expect "set, dial check raises: does not install" 1 "$ON" "$WORK/engine"
expect "set, no dial module: does not install" 1 "$ON" "$WORK/empty"

# The start of the day asks before it installs.
asked="$(grep -n 'selfheal_sandbox_install_ok "' "$REPO_ROOT/scripts/start-the-day.sh" | head -1 | cut -d: -f1)"
installs="$(grep -n 'bash "$REPO_ROOT/scripts/install-sandbox-hook.sh" --local' "$REPO_ROOT/scripts/start-the-day.sh" | head -1 | cut -d: -f1)"
if [ -n "$asked" ] && [ -n "$installs" ] && [ "$asked" -lt "$installs" ]; then
  echo "  PASS: start-the-day asks first"; PASS=$((PASS + 1))
else
  echo "  FAIL: start-the-day asks first"; FAIL=$((FAIL + 1))
fi

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
