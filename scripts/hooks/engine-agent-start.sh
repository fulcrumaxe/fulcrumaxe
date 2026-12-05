#!/usr/bin/env bash
# PreToolUse(Agent|Task) hook. With cloud_bridge.operate true it first asks the cloud (decide
# engine_spawn) and exits 2 with a fixed reason on ask, halted or unreachable, so the Agent call does
# not run and no agent_started is emitted for it. Otherwise it emits agent_started, prints nothing and
# exits 0: with operate off or absent it can never block a spawn.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAYLOAD="$(cat)"
ENGINE_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# The operate switch is an authorisation input: read it from the trusted main checkout of the
# project, never from the engine dir (layout 2 has no config there) or a linked worktree's copy.
# Resolved in a subshell with the fx-paths variables cleared, so none of them can break the
# lookup; if it still cannot be resolved the spawn is refused (fail closed), never read from the
# engine dir.
# shellcheck source=../lib/project-root.sh
TRUSTED_ROOT="$(unset FX_ENGINE_DIR FX_PROJECT_ROOT FX_LAYOUT; source "$SCRIPT_DIR/../lib/project-root.sh" 2>/dev/null && fx_trusted_main_root 2>/dev/null)" || TRUSTED_ROOT=""
if [[ -z "$TRUSTED_ROOT" ]]; then
  echo "cloud unreachable; spawn refused (fail-closed)" >&2
  exit 2
fi
if [[ -f "$SCRIPT_DIR/../lib/cloud-spawn-gate.sh" ]]; then
  # shellcheck source=../lib/cloud-spawn-gate.sh
  source "$SCRIPT_DIR/../lib/cloud-spawn-gate.sh"
  _rc=0
  cloud_spawn_gate "$TRUSTED_ROOT" hook <<<"$PAYLOAD" >/dev/null || _rc=$?
  [[ "$_rc" -eq 0 ]] || exit 2
elif grep -qE '"operate"[[:space:]]*:[[:space:]]*(true|"|[^f[:space:]])' "$TRUSTED_ROOT/.autonomous-team/config.json" 2>/dev/null; then
  echo "cloud unreachable; spawn refused (fail-closed)" >&2
  exit 2
fi
timeout 10 python3 "$SCRIPT_DIR/../lib/engine_agent_events.py" started <<<"$PAYLOAD" >/dev/null 2>&1 || true
exit 0
