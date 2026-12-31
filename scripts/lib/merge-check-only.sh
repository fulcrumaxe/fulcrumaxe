#!/usr/bin/env bash
# scripts/lib/merge-check-only.sh — merge-and-hook.sh --check-only: what each
# gate said, printed as one JSON line. Sourced, defines functions only.
#
# A gate reads "not run" until the run says otherwise:
#   passed       it ran on this head and was satisfied
#   overridden   a --force flag stepped over it
#   refused      it is the gate that ended the run
#   not needed   it was looked at and this pull request does not need it
#   not run      not reached, does not apply to this pull request, or could not
#                be established (CI switched off or not configured, mergeability
#                not yet computed, a gate only a real merge may ask)
#
# "ok" (and exit 0) means: nothing overridden, no --force flag, no "reason", and
# every gate in MC_CORE passed or was not needed. Gates outside MC_CORE apply to
# some pull requests only; when one applies and is not satisfied the run has
# already ended as refused.

MC_CORE="labels label_freshness two_gate security_review mergeable ci_provenance ci same_head"
MC_ALL="author_trusted overlay_only product_branch labels label_freshness browser_test two_gate security_review mergeable ci_provenance ci cloud_decide same_head"
declare -A _MC=()
_MC_NOW=""
_MC_FORCED=()
_MC_BASE=""
_MC_HEAD=""
_MC_REASON=""

mc_gate() { _MC_NOW="$1"; }                  # the gate being run now
mc_pass() { _MC["${1:-$_MC_NOW}"]="passed"; }
mc_override() { _MC["$1"]="overridden"; }
mc_not_needed() { _MC["$_MC_NOW"]="not needed"; }
# mc_blocked <reason> — the current gate cannot be run here, so "ok" is false.
mc_blocked() { _MC_REASON="$1"; _MC_NOW=""; echo "[merge-and-hook] $1" >&2; }

# mc_start [force flags...]: from here on stdout carries the JSON line only, the
# audit helpers write nothing (nothing is merged or bypassed), and the line is
# printed however the run ends.
mc_start() {
  _MC_FORCED=("$@")
  exec 3>&1 1>&2
  # No program started from here gets descriptor 3, so none can write the line.
  gh() { command gh "$@" 3>&-; }
  git() { command git "$@" 3>&-; }
  bash() { command bash "$@" 3>&-; }
  timeout() { command timeout "$@" 3>&-; }
  jq() { command jq "$@" 3>&-; }
  # -B and the variable: a check leaves no cache folders behind.
  python3() { command python3 -B "$@" 3>&-; }
  export PYTHONDONTWRITEBYTECODE=1
  ci_write_audit() { :; }
  _ci_write_audit_row() { :; }
  trap _mc_report EXIT
}

# mc_operate_off <lib dir> <root> — 0 only if cloud_bridge.operate is plainly off,
# read as cloud_decide.py reads it. Anything unreadable is not off.
mc_operate_off() {
  python3 -I -c 'import sys
sys.path.insert(0, sys.argv[1])
import cloud_decide as cd
sys.exit(1 if cd.operate_enabled(cd.load_bridge(sys.argv[2])) else 0)' "$1" "$2" >/dev/null 2>&1
}

mc_head() { _MC_HEAD="$1"; _MC_BASE="$(_mc_read_base "$2" "$3")"; }
_mc_read_base() { gh pr view "$1" --repo "$2" --json baseRefName --jq '.baseRefName // ""' 2>/dev/null || true; }
# The base, like the head, has to be the one the run began with.
mc_same_base() { [[ -n "$_MC_BASE" && "$(_mc_read_base "$1" "$2")" == "$_MC_BASE" ]]; }

_mc_report() {
  local rc=$? gate ok=true states=()
  trap - EXIT
  if [[ "$rc" -ne 0 && -n "$_MC_NOW" && -z "${_MC[$_MC_NOW]:-}" ]]; then
    _MC[$_MC_NOW]="refused"
  fi
  [[ "$rc" -eq 0 && ${#_MC_FORCED[@]} -eq 0 && -z "$_MC_REASON" ]] || ok=false
  for gate in $MC_CORE; do
    [[ "${_MC[$gate]:-}" == "passed" || "${_MC[$gate]:-}" == "not needed" ]] || ok=false
  done
  for gate in $MC_ALL; do
    states+=("$gate=${_MC[$gate]:-not run}")
    [[ "${_MC[$gate]:-}" != "overridden" ]] || ok=false
  done
  python3 -I - "${_PR_REPO:-}" "${PR:-}" "$_MC_HEAD" "$_MC_BASE" "${PR_PLANE_NAME:-}" "$ok" \
    "${_MC_FORCED[*]:-}" "$_MC_REASON" "${GATE1_RECEIPT_CHECK_NOTICE:-}" "${states[@]}" <<'PYEOF' >&3 || rc=1
import json
import sys

repo, pr, head, base, plane, ok, forced, reason, notice, *states = sys.argv[1:]
print(json.dumps({"repo": repo, "pr": int(pr) if pr.isdigit() else pr, "head_sha": head,
                  "base": base, "plane": plane, "ok": ok == "true",
                  "force_flags": forced.split(), "reason": reason, "notice": notice,
                  "gates": dict(s.split("=", 1) for s in states)}))
PYEOF
  if [[ "$ok" != "true" && "$rc" -eq 0 ]]; then
    rc=1
  fi
  exit "$rc"
}
