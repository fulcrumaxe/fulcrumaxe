#!/usr/bin/env bash
# scripts/lib/plane-config.sh — where the day and a merge call plane-parity.sh.
# Sourced by start-the-day.sh and post-merge-hook.sh; defines functions only.
#
# EVERYTHING HERE IS SILENT AND DOES NOTHING unless .autonomous-team/config.json
# says "plane_mirror": true. With it on, "code_repo" must name a second
# repository: anything less is said, never skipped quietly.
#
#   pc_mirror_wanted       0 iff config.json has "plane_mirror": true.
#   pc_assert_mirror root  0 when mirroring is off or completely configured;
#                          else 1 with the reasons. Complete means code_repo in
#                          BOTH config.json and project.json (bash and
#                          TypeScript read the first, Python the second), the
#                          two equal, and neither the Discussion repository.
#   pc_parity_report root  start of day: fetch the public remote and print
#                          "planes in parity" or the paths that differ.
#   pc_sync_step root scripts-dir pr
#                          after a code-plane merge: plane-parity.sh sync, with
#                          the token of config "plane_sync_admin_user" for that
#                          one command when it is set and readable. A failure
#                          posts a needs-boss line to the team log and returns
#                          1; the merge itself is never reported as failed.

_PC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/plane-parity.sh
source "$_PC_LIB_DIR/plane-parity.sh"

pc_mirror_wanted() {
  _pp_load_resolvers
  local root="${1:-$(fx_own_project_root)}"
  python3 -I -c '
import json, sys
try:
    with open(sys.argv[1]) as f:
        sys.exit(0 if json.load(f).get("plane_mirror") is True else 1)
except FileNotFoundError:
    sys.exit(1)
except (OSError, ValueError, AttributeError):
    sys.exit(2)  # there but unreadable: a merge does not take that for "off"
' "$root/.autonomous-team/config.json"
}

pc_assert_mirror() {
  pc_mirror_wanted "$1" || return 0
  python3 -I - "$1/.autonomous-team/config.json" "$1/.autonomous-team/project.json" <<'PYEOF'
import json
import sys


def load(path):
    try:
        with open(path) as fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:  # unreadable or malformed: never guess
        print(f"plane_mirror is on but {path} cannot be read: {exc}", file=sys.stderr)
        raise SystemExit(1)
    return data if isinstance(data, dict) else {}


def s(data, key):
    value = data.get(key, "")
    return value.strip().lower() if isinstance(value, str) else ""


cfg, proj = load(sys.argv[1]), load(sys.argv[2])
cc, pc = s(cfg, "code_repo"), s(proj, "code_repo")
discussion = {v for v in (s(cfg, "discussion_repo") or s(cfg, "repo"),
                          s(proj, "discussion_repo") or s(proj, "repo")) if v}
problems = []
if not cc:
    problems.append("config.json does not set code_repo")
if not pc:
    problems.append("project.json does not set code_repo")
if cc and pc and cc != pc:
    problems.append("code_repo differs between config.json and project.json")
if not discussion:
    problems.append("the Discussion repo cannot be determined")
if {cc, pc} & discussion:
    problems.append("code_repo is the Discussion repo, so there is no second repository")
if problems:
    print("plane_mirror is on but the two repositories are not completely configured:", file=sys.stderr)
    for problem in problems:
        print(f"  - {problem}", file=sys.stderr)
    raise SystemExit(1)
PYEOF
}

pc_parity_report() {
  local root="$1" remote out rc=0
  pc_mirror_wanted || return 0
  remote="${PP_PUBLIC_REMOTE:-code-plane}"
  echo ""
  echo "## Plane parity (private main minus overlay vs ${remote}/main)"
  if ! out="$(cd "$root" && _pp_fetch "$remote" 2>&1)"; then
    echo "  🔴 could not fetch the '$remote' remote — plane parity not checked."
    echo "     Add it with: git remote add $remote <public repo url>"
    printf '%s\n' "$out" | sed -e 's#//[^/@[:space:]]*@#//#g' -e 's/^/     /'
    return 2
  fi
  out="$(cd "$root" && bash "$_PC_LIB_DIR/plane-parity.sh" check 2>&1)" || rc=$?
  case "$rc" in
    0) echo "  $out" ;;
    1) echo "  🔴 $(printf '%s\n' "$out" | head -n 1)"
       printf '%s\n' "$out" | tail -n +2 | sed 's/^/     /' ;;
    *) echo "  🔴 plane parity could not be checked (exit $rc):"
       printf '%s\n' "$out" | sed 's/^/     /' ;;
  esac
  return "$rc"
}

# _pc_sync_failed scripts-dir pr message — the needs-boss line; returns 1.
_pc_sync_failed() {
  local msg="[$(date +%H:%M)] needs-boss: plane-parity sync failed after PR #$2 was merged. The merge itself succeeded; private main is not yet in step with the code plane. $3"
  bash "$1/rotate-team-log.sh" comment "$msg" \
    || echo "[post-merge-hook] Warning: team-log comment for the plane-parity failure failed (non-fatal)" >&2
  echo "[post-merge-hook] $msg" >&2
  return 1
}

# Needs PR_PLANE_NAME (set by pr_plane_resolve) to be "code".
pc_sync_step() {
  local root="$1" scripts_dir="$2" pr="$3" out rc=0 admin="" tok=""
  pc_mirror_wanted || return 0
  if [[ "${PR_PLANE_NAME:-}" != "code" ]]; then
    echo "[post-merge-hook] PR #$pr was not a code-plane merge — plane parity sync skipped"
    return 0
  fi
  if ! pc_assert_mirror "$root"; then
    _pc_sync_failed "$scripts_dir" "$pr" "Nothing was synced: plane_mirror is only half configured (see the reasons above)."
    return 1
  fi
  echo "[post-merge-hook] Syncing private main with the code plane after PR #$pr"
  # A protected private main refuses the default token's push, so the sync runs
  # with the admin user's token. It is read for this one command only: never
  # exported, never printed, and masked out of the sync's own output.
  admin="$(_repo_trim "$(_repo_config_field plane_sync_admin_user)")"
  if [[ "$admin" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,38})$ ]]; then
    # a hung keyring read must not hang the hook
    if command -v timeout >/dev/null 2>&1; then tok="$(timeout 10 gh auth token --user "$admin" 2>/dev/null)" || tok=""
    else tok="$(gh auth token --user "$admin" 2>/dev/null)" || tok=""; fi
    tok="$(_repo_trim "$tok")"
  fi
  if [[ -n "$tok" ]]; then
    out="$(cd "$root" && GH_TOKEN="$tok" bash "$_PC_LIB_DIR/plane-parity.sh" sync 2>&1)" || rc=$?
    out="${out//"$tok"/[token]}"
  else
    echo "[post-merge-hook] plane sync: no admin user configured (or its token is unavailable); a protected private main will refuse the push"
    out="$(cd "$root" && bash "$_PC_LIB_DIR/plane-parity.sh" sync 2>&1)" || rc=$?
  fi
  tok=""
  printf '%s\n' "$out"
  [[ "$rc" -eq 0 ]] && return 0
  _pc_sync_failed "$scripts_dir" "$pr" "Exit $rc: run 'bash $_PC_LIB_DIR/plane-parity.sh sync' in the project and read it (3 = drift on a public path, 4 = push rejected twice, 5 = the sync hook refused)."
}
