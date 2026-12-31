#!/usr/bin/env bash
# tests/test_plane_config.sh — scripts/lib/plane-config.sh: silent and idle
# while "plane_mirror" is off, refusing half a setup when it is on.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/tests/helpers/assert.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/plane-config-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
P="$TMP/project"; mkdir -p "$P/scripts/lib" "$P/.autonomous-team" "$TMP/bin"
cp "$REPO_ROOT"/scripts/lib/{plane-config,plane-parity,repo-resolve,project-root,fx-paths}.sh "$P/scripts/lib/"
# Stand-ins that leave a trace: with the mirror off nothing may call them.
for tool in git gh; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nexit 1\n' "$tool" "$TMP" > "$TMP/bin/$tool"
  chmod +x "$TMP/bin/$tool"
done
printf '#!/bin/sh\necho "log $*" >> "%s/calls"\n' "$TMP" > "$P/scripts/rotate-team-log.sh"

config() { printf '%s\n' "$1" > "$P/.autonomous-team/config.json"; }
project() { printf '%s\n' "$1" > "$P/.autonomous-team/project.json"; }
# run <function> [args] — in a shell that sourced the library; RC and OUT.
run() {
  RC=0
  OUT="$(PATH="$TMP/bin:$PATH" PR_PLANE_NAME=code bash -c '
    set -uo pipefail; source "$0/scripts/lib/plane-config.sh"; "$@"' "$P" "$@" 2>&1)" || RC=$?
}

# ── off: an existing install, with or without a second repository ────────────
for off in '{}' '{"repo": "acme/plans", "code_repo": "acme/public", "pr_plane_default": "code"}'; do
  config "$off"; rm -f "$TMP/calls"
  before="$(cd "$P" && find . -type f -exec cksum {} + | sort)"
  for call in "pc_assert_mirror $P" "pc_parity_report $P" "pc_sync_step $P $P/scripts 7"; do
    # shellcheck disable=SC2086
    run $call
    _assert_eq "off: ${call%% *} succeeds ($off)" "0" "$RC"
    _assert_eq "off: ${call%% *} says nothing ($off)" "" "$OUT"
  done
  # Finding the project may ask git where it is; nothing else is run.
  _assert_eq "off: no fetch, sync, gh or team log ($off)" "" \
    "$(grep -v '^git rev-parse ' "$TMP/calls" 2>/dev/null || true)"
  _assert_eq "off: no file changed ($off)" "$before" "$(cd "$P" && find . -type f -exec cksum {} + | sort)"
done

# A value that is neither true nor false is not read as "off".
config '{"plane_mirror": "true", "code_repo": "acme/public"}'
run pc_mirror_wanted "$P"
_assert_eq "neither: plane_mirror as a string is refused, not off" "2" "$RC"
case "$OUT" in
  *"neither true nor false"*) _assert_eq "neither: says why" "1" "1" ;;
  *) _assert_eq "neither: says why" "neither true nor false" "$OUT" ;;
esac

# ── on: complete or refused ──────────────────────────────────────────────────
ON='{"plane_mirror": true, "repo": "acme/plans", "code_repo": "acme/public"}'
config "$ON"; project '{"repo": "acme/plans", "code_repo": "acme/public"}'
run pc_assert_mirror "$P"
_assert_eq "on: a complete setup passes" "0" "$RC"

project '{"repo": "acme/plans"}'
run pc_assert_mirror "$P"
_assert_eq "on: code_repo missing from project.json refuses" "1" "$RC"
_assert_contains "on: says where" "project.json" "$OUT"

project '{"repo": "acme/plans", "code_repo": "acme/other"}'
run pc_assert_mirror "$P"
_assert_eq "on: two different code repos refuse" "1" "$RC"

config '{"plane_mirror": true, "repo": "acme/plans"}'; project '{"repo": "acme/plans"}'
run pc_assert_mirror "$P"
_assert_eq "on: no code_repo at all refuses" "1" "$RC"

config '{"plane_mirror": true, "repo": "acme/plans", "code_repo": "acme/plans"}'
project '{"repo": "acme/plans", "code_repo": "acme/plans"}'
run pc_assert_mirror "$P"
_assert_eq "on: the Discussion repo as code repo refuses" "1" "$RC"

# ── on: the report and the sync speak when they cannot work ──────────────────
config "$ON"; project '{"repo": "acme/plans", "code_repo": "acme/public"}'; rm -f "$TMP/calls"
run pc_parity_report "$P"
_assert_eq "report: a failed fetch is status 2" "2" "$RC"
_assert_contains "report: says so" "could not fetch" "$OUT"

rm -f "$TMP/calls"
run pc_sync_step "$P" "$P/scripts" 7
_assert_eq "sync: a failure is status 1" "1" "$RC"
_assert_contains "sync: asks for a person" "needs-boss" "$OUT"
_assert_contains "sync: and logs it" "log comment" "$(cat "$TMP/calls")"
_assert_contains "sync: says no admin user is configured" "no admin user configured" "$OUT"

# The merge checks both config files, as the start of the day does.
project '{"repo": "acme/plans", "code_repo": "acme/other"}'
rm -f "$TMP/calls"
run pc_sync_step "$P" "$P/scripts" 7
_assert_eq "sync: a half configuration is status 1" "1" "$RC"
_assert_contains "sync: says half configured" "only half configured" "$OUT"
_assert_contains "sync: asks for a person for that too" "needs-boss" "$OUT"
_assert_not_contains "sync: and does not fetch" "git fetch" "$(cat "$TMP/calls")"

summary
