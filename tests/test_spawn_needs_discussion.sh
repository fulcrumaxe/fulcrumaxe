#!/usr/bin/env bash
# tests/test_spawn_needs_discussion.sh — an executor starts only against a Discussion
# with a Spec (or as a fix round on an open PR), under either of its names.
#
# The spawn script and its gates run from a throwaway copy of the engine; GitHub, the
# Discussion read and the pre-spawn check are stand-ins. No Claude CLI is involved.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
P="$WORK/project"
mkdir -p "$P/.autonomous-team" "$WORK/bin" "$WORK/home" "$WORK/state" "$WORK/fleet"
cp -r "$REPO_ROOT/scripts" "$REPO_ROOT/fx_engine" "$P/"
git init -q "$P"
# Both files, as an install writes them: the Python side reads project.json.
printf '{"repo": "acme/plans"}\n' >"$P/.autonomous-team/config.json"
printf '{"repo": "acme/plans"}\n' >"$P/.autonomous-team/project.json"

for name in claude tmux systemctl crontab; do
  printf '#!/bin/sh\nexit 97\n' >"$WORK/bin/$name"
done
cat >"$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"pulls/7 "*".state"*) echo open ;;
  *"pulls/8 "*".state"*) echo closed ;;
  *pulls/*) printf '0123456789012345678901234567890123456789\tfeature-x\n' ;;
  *graphql*) echo '{"body":"planned_prs: 1","comments":{"pageInfo":{"hasNextPage":false},"nodes":[]}}' ;;
  *) echo '[]' ;;
esac
STUB
chmod +x "$WORK/bin/"*

for name in pre-spawn-check.sh post-agent-hook.sh rotate-team-log.sh setup-state-dir.sh; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$P/scripts/$name"
done
# The spawn script reads the JSON from a line starting "{" to a line that is just "}".
cat >"$P/scripts/pre-spawn-check.sh" <<'STUB'
#!/usr/bin/env bash
cat <<'JSON'
{
  "allowed": true,
  "persona_voice": "",
  "working_principles": "",
  "self_observe_gate": "",
  "gate_context": {"gates": {}}
}
JSON
STUB
printf '# no token in this test\n' >"$P/scripts/lib/gh-token.sh"
# Discussion 1 has a Spec; Discussion 2 is still being discussed.
cat >"$P/fx_engine/discussion_cache.py" <<'STUB'
import sys
number = next((a for a in sys.argv[1:] if a.isdigit()), "")
status = {"1": "SPEC_READY", "2": "DISCUSSING"}.get(number, "")
print(f"<!-- STATUS:{status} SINCE:2026-01-01T00:00:00Z -->\n\nbody")
STUB

export HOME="$WORK/home" PATH="$WORK/bin:$PATH" CLAUDE_BIN=/bin/false
export AUTONOMOUS_TEAM_STATE_DIR="$WORK/state" AUTONOMOUS_FLEET_STATE_DIR="$WORK/fleet"
unset FX_ENGINE_DIR FX_PROJECT_ROOT FX_LAYOUT SPAWN_AGENT_ALLOW_NO_SPEC ROUTE_VIA_DISPATCHER

PASS=0
FAIL=0
OUT="" RC=0
spawn() { # args for the spawn script
  OUT="$(cd "$P" && OVERRIDE_CAP=1 SPAWN_AGENT_SKIP_EXIT_TRAP=1 \
    timeout 60 bash "$P/scripts/spawn-agent.sh" "$@" --task-prompt "the-task-text" 2>&1)"
  RC=$?
}
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "  FAIL: $1 (rc=$RC)"; printf '%s\n' "$OUT" | tail -n 8; FAIL=$((FAIL + 1)); }
refused() { # name, text the refusal must hold
  if [[ $RC -ne 0 && "$OUT" == *"$2"* && "$OUT" != *the-task-text* ]]; then ok "$1"; else no "$1"; fi
}
started() { # name
  if [[ $RC -eq 0 && "$OUT" == *the-task-text* ]]; then ok "$1"; else no "$1"; fi
}

for role in executor fx-executor fulcrumaxe:executor; do
  spawn --role "$role"
  refused "$role without a Discussion is refused and told what to do" "start project-manager first"
  spawn --role "$role" --discussion 2
  refused "$role on a Discussion without a ready Spec is refused" "not SPEC_READY"
done
spawn --role executor --discussion 1
started "an executor on a ready Discussion starts"
spawn --role fx-executor --discussion 1
started "fx-executor on a ready Discussion starts"
SPAWN_AGENT_ALLOW_NO_SPEC=1 spawn --role executor
if [[ "$OUT" == *"SPAWN_AGENT_ALLOW_NO_SPEC=1"*"without a Spec check"* ]]; then
  started "the override starts it and says so"
else
  no "the override starts it and says so"
fi
spawn --role executor --pr 7 --pr-plane code
started "a fix round on an open PR starts without a Discussion"
spawn --role executor --pr 8 --pr-plane code
refused "a closed PR does not stand in for a Discussion" "PR #8 is closed"
spawn --role project-manager
started "project-manager starts without a Discussion"
spawn --role researcher
started "researcher starts without a Discussion"

echo "passed $PASS, failed $FAIL"
[[ $FAIL -eq 0 ]]
