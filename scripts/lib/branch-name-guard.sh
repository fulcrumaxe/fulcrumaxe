#!/usr/bin/env bash
# scripts/lib/branch-name-guard.sh — refuse branch names the engine must not use
# for its own work.
#
# `fx/` is reserved. The cloud's install opens its install and update pull
# requests from `fx/...` branches and the owner merges them by hand;
# scripts/merge-and-hook.sh refuses every `fx/` head on the Discussion plane.
# An engine agent that copies the naming opens a PR nobody on the engine can
# merge. Use any other name: `engine/<name>`, or just `<name>`.
#
# One exception: in two-repo mode `coldstart.sh --code-repo` writes
# `code_branch_prefix: "fx/"` and the engine's code-plane branches must be
# `fx/<name>` (the relay accepts nothing else; the PR is on the code plane,
# which merge-and-hook.sh does not refuse). That is allowed only with
# `--plane code` and only while the config prefix is exactly "fx/".
#
# CLI:   scripts/lib/branch-name-guard.sh check <branch> [--plane code|discussion]
#        exit 0 allowed; exit 5 reserved prefix (message on stderr); exit 2 usage.
# Source: branch_name_guard_check <branch> [plane]   (same return codes)
#
# Config lookup: AUTONOMOUS_TEAM_CONFIG, else <git toplevel>/.autonomous-team/config.json.

_bng_prefix() {
  local cfg="${AUTONOMOUS_TEAM_CONFIG:-}" top
  if [[ -z "$cfg" ]]; then
    top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    [[ -n "$top" ]] && cfg="$top/.autonomous-team/config.json"
  fi
  [[ -n "$cfg" && -f "$cfg" ]] || return 0
  python3 -I -c '
import json, sys
try:
    v = json.load(open(sys.argv[1])).get("code_branch_prefix", "")
except Exception:
    v = ""
print(v if isinstance(v, str) else "")
' "$cfg" 2>/dev/null || true
}

branch_name_guard_check() {
  local branch="${1:-}" plane="${2:-discussion}"
  if [[ -z "$branch" ]]; then
    echo "branch-name-guard: no branch name given" >&2
    return 2
  fi
  [[ "$branch" == fx/* ]] || return 0
  if [[ "$plane" == "code" && "$(_bng_prefix)" == "fx/" ]]; then
    return 0
  fi
  echo "branch-name-guard: REFUSED — branch '$branch' starts with fx/, a prefix reserved for the cloud's install. Its pull requests are merged by the owner by hand and merge-and-hook.sh refuses them, so the engine could not merge yours. Use another prefix, for example 'engine/<name>' or just '<name>'." >&2
  return 5
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -uo pipefail
  if [[ "${1:-}" != "check" || -z "${2:-}" ]]; then
    echo "usage: branch-name-guard.sh check <branch> [--plane code|discussion]" >&2
    exit 2
  fi
  _b="$2"; _p="discussion"
  if [[ "${3:-}" == "--plane" ]]; then
    _p="${4:-}"
    [[ "$_p" == "code" || "$_p" == "discussion" ]] || { echo "branch-name-guard: --plane must be code or discussion" >&2; exit 2; }
  elif [[ -n "${3:-}" ]]; then
    echo "usage: branch-name-guard.sh check <branch> [--plane code|discussion]" >&2; exit 2
  fi
  branch_name_guard_check "$_b" "$_p"
  exit $?
fi
