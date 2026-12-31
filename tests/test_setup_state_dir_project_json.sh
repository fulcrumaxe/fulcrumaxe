#!/usr/bin/env bash
# setup-state-dir.sh uses the project's own state_dir from project.json, not the
# shared folder in the home folder, and refuses a relative one.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAIL=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1: want '$3' got '$2'"; FAIL=1; fi; }

# A copy of the two folders the script needs, with a project.json of its own.
mkdir -p "$TMP/tree/.autonomous-team" "$TMP/home"
printf '{}\n' > "$TMP/tree/.autonomous-team/engine-install.json"
cp -r "$ROOT/scripts" "$ROOT/fx_engine" "$TMP/tree/"

run() {
  env -u AUTONOMOUS_TEAM_STATE_DIR HOME="$TMP/home" SETUP_STATE_REPO_ROOT="$TMP/tree" \
    bash "$TMP/tree/scripts/setup-state-dir.sh" > "$TMP/out" 2>&1
}

printf '{"state_dir": "%s"}\n' "$TMP/own-state" > "$TMP/tree/.autonomous-team/project.json"
run; check "succeeds with state_dir set" "$?" 0
check "makes the project's folder" "$([ -d "$TMP/own-state/blackboard" ] && echo yes || echo no)" yes
check "leaves the home folder alone" "$([ -e "$TMP/home/.autonomous-forever-state" ] && echo yes || echo no)" no

printf '{"state_dir": "relative/state"}\n' > "$TMP/tree/.autonomous-team/project.json"
run; rc=$?
check "refuses a relative state_dir" "$([ "$rc" -ne 0 ] && echo refused || echo ran)" refused

exit "$FAIL"
