#!/usr/bin/env bash
# tests/helpers/assert.sh - shared assertions for the shell tests. Source it,
# then finish with `summary` (prints the tally, exits non-zero on any FAIL).
# No test may open the desktop's password window: git fails instead of asking.
export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=true SSH_ASKPASS=

PASS=0
FAIL=0

_fail() {
  FAIL=$((FAIL + 1))
  echo "FAIL: $1"
  shift
  printf '      %s\n' "$@"
}
_assert_eq() {
  if [[ "$3" == "$2" ]]; then PASS=$((PASS + 1)); else _fail "$1" "expected: '$2'" "actual:   '$3'"; fi
}
_assert_contains() {
  if [[ "$3" == *"$2"* ]]; then PASS=$((PASS + 1)); else _fail "$1" "expected to contain: '$2'" "----- full text -----" "$3"; fi
}
_assert_not_contains() {
  if [[ "$3" != *"$2"* ]]; then PASS=$((PASS + 1)); else _fail "$1" "expected NOT to contain: '$2'" "----- full text -----" "$3"; fi
}
summary() {
  echo ""
  echo "Results: $PASS passed, $FAIL failed"
  [[ "$FAIL" -eq 0 ]]
}
