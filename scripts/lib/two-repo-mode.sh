#!/usr/bin/env bash
# scripts/lib/two-repo-mode.sh — is this install in Forge two-repo mode?
#
#   two_repo_mode_active   0 when .autonomous-team/config.json names a
#                          code_repo that differs from its repo and carries a
#                          code_default_branch (what `coldstart.sh --code-repo
#                          --code-default-branch` writes); 1 otherwise.
#
# In two-repo mode the engine never deletes a code-plane branch after a merge:
# the relay it pushes through has no delete right, and the public repo's own
# "automatically delete head branches" setting does that job.
#
# AUTONOMOUS_TEAM_CONFIG overrides the config path (tests).

_trm_config_path() {
  if [[ -n "${AUTONOMOUS_TEAM_CONFIG:-}" ]]; then
    printf '%s\n' "$AUTONOMOUS_TEAM_CONFIG"
  else
    # The project's main checkout, not the engine's folder (layout 2): this
    # decides how code is reviewed and merged. Nothing in the environment moves it.
    local lib root
    lib="$(dirname "${BASH_SOURCE[0]}")"
    root="$(unset FX_ENGINE_DIR FX_PROJECT_ROOT FX_LAYOUT; source "$lib/project-root.sh" 2>/dev/null && fx_trusted_main_root 2>/dev/null)" || root=""
    printf '%s\n' "${root:-$(cd "$lib/../.." && pwd)}/.autonomous-team/config.json"
  fi
}

# _trm_read KEY — value of a string key, empty when absent or unreadable.
_trm_read() {
  python3 -I -c '
import json, sys
try:
    v = json.load(open(sys.argv[1])).get(sys.argv[2], "")
except Exception:
    v = ""
print(v if isinstance(v, str) else "")
' "$(_trm_config_path)" "$1" 2>/dev/null
}

two_repo_mode_active() {
  local code branch repo
  code="$(_trm_read code_repo)"
  branch="$(_trm_read code_default_branch)"
  repo="$(_trm_read repo)"
  [[ -n "$code" && -n "$branch" && "${code,,}" != "${repo,,}" ]]
}
