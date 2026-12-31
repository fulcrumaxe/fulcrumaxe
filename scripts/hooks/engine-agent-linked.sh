#!/usr/bin/env bash
# PostToolUse(Agent|Task) hook: emit agent_linked (spawn id -> agent id). Observe-only: prints
# nothing and always exits 0, so it can never block anything.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAYLOAD=$(cat)
timeout 10 python3 "$SCRIPT_DIR/../lib/engine_agent_events.py" linked <<<"$PAYLOAD" >/dev/null 2>&1 || true
# Note the agent's id in the stats store, so one that never reports a stop is known.
# (An installed engine serves the project it sits in, not the copy in a worktree.)
case "$SCRIPT_DIR" in
  */.fulcrumaxe/engine/scripts/hooks)
    export FX_PROJECT_ROOT="${SCRIPT_DIR%/.fulcrumaxe/engine/scripts/hooks}"
    unset FX_LAYOUT FX_ENGINE_DIR ;;
esac
(
  # The project names its state folder; without it the note would go to the default one.
  [[ ! -f "$SCRIPT_DIR/../lib/state-dir.sh" ]] || source "$SCRIPT_DIR/../lib/state-dir.sh" || exit 1
  timeout 10 python3 "$SCRIPT_DIR/../../fx_engine/agent_run_measured.py" seen <<<"$PAYLOAD"
) >/dev/null 2>&1 || true
exit 0
