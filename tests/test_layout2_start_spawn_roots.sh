#!/usr/bin/env bash
# tests/test_layout2_start_spawn_roots.sh -- in an installed project (engine under
# .fulcrumaxe/engine) the files read at the start of a day and around a spawn are
# the project's, not the engine folder's.
# Run: bash tests/test_layout2_start_spawn_roots.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$HERE/.." && pwd -P)"
T="$(readlink -f "$(mktemp -d)")"
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
check() { # name want got
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: want [$2] got [$3]"; fi
}
export HOME="$T/home" AUTONOMOUS_TEAM_STATE_DIR="$T/state" GIT_CEILING_DIRECTORIES="$T"
mkdir -p "$HOME" "$AUTONOMOUS_TEAM_STATE_DIR"
unset FX_LAYOUT FX_PROJECT_ROOT FX_ENGINE_DIR PERSONA_DIR AUTONOMOUS_TEAM_REPO

P="$T/project"; E="$P/.fulcrumaxe/engine"
mkdir -p "$P/.autonomous-team" "$P/.claude" "$P/sub" "$E/scripts/lib" "$E/fx_engine"
printf '{"layout": 2}' >"$P/.autonomous-team/engine-install.json"
printf '{"budget": {"session_ceiling": 4321}}' >"$P/.autonomous-team/config.json"
printf '{"hooks": {"SubagentStop": [{"hooks": [{"type": "command", "command": "true"}]}]}}' >"$P/.claude/settings.json"
cp "$ROOT"/scripts/lib/*.sh "$E/scripts/lib/"
cp "$ROOT"/fx_engine/*.py "$E/fx_engine/"
git -C "$P" init -q

# Shell libraries, sourced from a folder inside the project.
got="$(cd "$P/sub" && bash -c 'source "$1"; echo "$PERSONA_DIR"' _ "$E/scripts/lib/persona.sh")"
check "personas are the project's" "$P/.autonomous-team/personas" "$got"
got="$(cd "$P/sub" && bash -c 'source "$1"; reconcile_grace_hook_registered && echo yes || echo no' _ "$E/scripts/lib/reconcile-grace.sh" 2>/dev/null)"
check "a hook registered in the project's settings is seen" yes "$got"

# Without a repository the spawn templates still load; writing a prompt is refused.
got="$(cd "$P/sub" && python3 - "$E" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from fx_engine import spawn_templates

try:
    spawn_templates._require_repo()
    print("accepted")
except RuntimeError:
    print("refused")
PY
)"
check "a spawn prompt is refused without a repository" refused "$got"
# The drift check needs one named.
printf '{"repo": "acme/widget"}' >"$P/.autonomous-team/project.json"

# Python modules, started outside the engine folder.
pyout="$(cd "$P/sub" && python3 - "$E" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from fx_engine import agent_cards, budget, context_manager, lessons, prompt_drift, spawn_guard, trigger

print("agent_cards", agent_cards.AgentCards()._dir)
print("seen_db", budget._resolve_seen_db())
print("ceiling", budget._load_config()["session_ceiling"])
print("context", context_manager.ProjectContext()._state_dir)
print("lessons", lessons._lessons_dir())
print("spawn_guard", spawn_guard._STATS_FILE)
print("lock", trigger.LOCK_PATH)


class Seen(Exception):
    pass


def stop(path):
    raise Seen(path)


prompt_drift.extract_claude_md_rules = stop
try:
    prompt_drift.check_drift()
except Seen as s:
    print("claude_md", s.args[0])
PY
)"
got() { sed -n "s/^$1 //p" <<<"$pyout"; }
check "agent cards" "$P/.autonomous-team/agents" "$(got agent_cards)"
check "hook dedup store" "$P/.autonomous-team/hook-events/seen.sqlite" "$(got seen_db)"
check "budget ceiling from the project's config" 4321 "$(got ceiling)"
check "project context" "$P/.autonomous-team" "$(got context)"
check "lessons" "$P/.autonomous-team/lessons" "$(got lessons)"
check "spawn guard stats" "$P/.autonomous-team/spawn-guard-stats.json" "$(got spawn_guard)"
check "loop lock" "$P/.autonomous-team/loop.lock" "$(got lock)"
check "drift check reads the project's CLAUDE.md" "$P/CLAUDE.md" "$(got claude_md)"

# The loop preflight runs from the project and still finds the engine's programs.
cp "$ROOT/scripts/loop-preflight.sh" "$E/scripts/"
for m in budget registry control_plane context_manager; do
  printf 'import os\nwith open(os.environ["CWD_LOG"], "a") as f:\n    f.write("%s " + os.getcwd() + "\\n")\nprint("{}")\n' "$m" >"$E/fx_engine/$m.py"
done
(cd "$E" && CWD_LOG="$T/cwd.log" bash scripts/loop-preflight.sh) >/dev/null 2>&1
check "preflight reaches every engine program" "budget context_manager control_plane registry" \
  "$(cut -d' ' -f1 "$T/cwd.log" 2>/dev/null | sort -u | paste -sd' ')"
check "preflight runs from the project" "$P" "$(cut -d' ' -f2- "$T/cwd.log" 2>/dev/null | sort -u)"

echo "start/spawn roots in an installed project: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
