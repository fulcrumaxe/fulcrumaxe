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

# No manifest: state links that are there are still checked.
printf '{"state_dir": "%s"}\n' "$TMP/own-state" > "$TMP/tree/.autonomous-team/project.json"
team="$TMP/tree/.autonomous-team"
said() { grep -qF -- "$1" "$TMP/out" && echo yes || echo no; }

: > "$team/audit.jsonl"
run; check "installed project, real file and no link: fine" "$?" 0
rm "$team/audit.jsonl"

: > "$TMP/own-state/audit.jsonl"
ln -s "$TMP/own-state/audit.jsonl" "$team/audit.jsonl"
run; check "installed project, sound link: fine" "$?" 0

ln -s "$TMP/own-state/gone.db" "$team/state.db"
run; check "installed project, broken link: fails" "$?" 1
check "names the broken link" "$(said "$team/state.db is a broken link")" yes
rm "$team/state.db"

: > "$team/state.db"
run; check "installed project, real file beside a link: fails" "$?" 1
check "names the real file" "$(said "$team/state.db is a real file")" yes
rm "$team/state.db"

# Neither a manifest nor an install record.
rm "$team/engine-install.json"
run; check "no manifest, sound link: fine" "$?" 0
rm "$team/audit.jsonl"
run; check "no manifest, nothing there: fails" "$?" 1

exit "$FAIL"
