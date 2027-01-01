#!/usr/bin/env bash
# scripts/lib/plane-merge-guards.sh — what merge-and-hook.sh refuses in a
# project that says "plane_mirror": true (see plane-config.sh). Sourced, defines
# functions only. With mirroring off both do nothing: no call, no output.
#
#   pm_merge_config_ok <root>   before a PR number is resolved: config.json is
#                               readable and, when mirroring is on, complete.
#   pm_merge_guards <root> <pr> <repo> <plane>
#                               on the public side the author must be in the
#                               trust set; on the private side every changed
#                               path must be on the overlay list.
#
# Both return 1 to refuse, with the reason on stderr. <root> is the trusted main
# checkout: a branch being merged must not be able to switch these off.

_PM_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/plane-config.sh
source "$_PM_LIB_DIR/plane-config.sh"

# _pm_mirror_state <root> — 0 mirroring is on, 1 it is off and that can be
# believed, 2 refuse (said). Off in the working copy is not believed when the
# default branch has it on.
_pm_mirror_state() {
  local root="${1:-$(fx_own_project_root)}" rc=0 committed theirs=""
  pc_mirror_wanted "$root" || rc=$?
  [[ "$rc" -ne 0 ]] || return 0
  if [[ "$rc" -gt 1 ]]; then
    echo "[merge-and-hook] ERROR: config.json of $root cannot be read, so whether it mirrors a public repository is unknown. Refusing to merge." >&2
    return 2
  fi
  if committed="$(_pp_committed_config "$root")"; then
    theirs="$(_pp_config_state plane_mirror bool <<<"$committed")" || theirs=""
  fi
  case "$theirs" in
    none) return 1 ;;
    on)
      echo "[merge-and-hook] ERROR: the default branch's config.json has plane_mirror on and the checkout at $root does not. Refusing to merge; bring the checkout up to date." >&2
      return 2 ;;
  esac
  _pp_two_repos "$root" || return 1
  echo "[merge-and-hook] ERROR: this project has two repositories and plane_mirror in the default branch's config.json cannot be read (fetch origin; it must be true or false), so whether the public-repository checks apply is unknown. Refusing to merge." >&2
  # Where the default branch is not there at all, say why and what to run.
  python3 -I "$_PM_LIB_DIR/two_repo_gate.py" missing "$root" >&2 || true
  return 2
}

pm_merge_config_ok() {
  local rc=0
  _pm_mirror_state "$1" || rc=$?
  [[ "$rc" -le 1 ]] || return 1
  if ! pc_assert_mirror "$1"; then
    echo "[merge-and-hook] ERROR: refusing to merge while plane_mirror is only half configured." >&2
    return 1
  fi
}

# pm_pin_host <root> — in a mirroring project every gh call of the merge, and of
# what runs after it, goes to the configured host ("plane_mirror_host",
# github.com when unset): GH_HOST from the environment must not choose. Setting
# it covers `gh api` paths too, which cannot name a host. Without mirroring
# nothing changes. "local" is a path remote, as in tests.
pm_pin_host() {
  local host
  pc_mirror_wanted "$1" || return 0
  host="$(python3 -I -c 'import json,re,sys
h = str(json.load(open(sys.argv[1])).get("plane_mirror_host") or "github.com").strip().lower()
if not re.fullmatch(r"[a-z0-9.-]+(:[0-9]+)?", h):
    sys.exit(1)
print(h)' "${1:-$(fx_own_project_root)}/.autonomous-team/config.json")" || {
    echo "[merge-and-hook] ERROR: plane_mirror_host in config.json is not a host name. Refusing to merge." >&2
    return 1
  }
  [[ "$host" == local ]] || export GH_HOST="$host"
}

# pm_default_plane <root> <plane-arg>: the plane to resolve a PR number on. An
# explicit argument wins; else, when mirroring, "pr_plane_default": "code" saves
# probing both repositories. Any other value refuses: a typo would silently
# bring the probe back.
pm_default_plane() {
  local value
  if [[ -n "$2" ]] || ! pc_mirror_wanted "$1"; then
    printf '%s' "$2"
    return 0
  fi
  local root="${1:-$(fx_own_project_root)}"
  value="$(python3 -I -c 'import json,sys
print(str(json.load(open(sys.argv[1])).get("pr_plane_default") or "").strip())' \
    "$root/.autonomous-team/config.json")" || return 1
  if [[ -n "$value" && "$value" != "code" ]]; then
    echo "[merge-and-hook] ERROR: pr_plane_default in config.json must be 'code' or unset, got '$value'. Refusing rather than guessing a plane." >&2
    return 1
  fi
  printf '%s' "$value"
}

# The public repository takes PRs from anyone, and review labels are set by
# someone who read what a PR says, not who wrote it. Trust is the author login
# GitHub authenticated, against the trust set of pr_comment_trust.py.
_pm_author_trusted() {
  local pr="$1" repo="$2" author rc=0
  author="$(gh pr view "$pr" --repo "$repo" --json author --jq '.author.login // ""' 2>/dev/null || true)"
  if [[ -z "$author" ]]; then
    echo "[merge-and-hook] ERROR: could not read the author of PR #$pr on $repo. Refusing to merge a PR whose author cannot be checked against the trust set." >&2
    return 1
  fi
  python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
import external_intake_gate as g
allow, status = g.resolve_trust_allowlist()
if sys.argv[2].lower() in {a.lower() for a in allow}:
    sys.exit(0)
sys.exit(3 if status == g.TRUST_STATUS_UNDETERMINED else 10)
' "$_PM_LIB_DIR" "$author" || rc=$?
  case "$rc" in
    0) echo "[merge-and-hook] author '$author' of PR #$pr is in the trust set." ;;
    3) echo "[merge-and-hook] ERROR: could not resolve the trust set, so PR #$pr by '$author' cannot be shown to be trusted. Refusing to merge." >&2 ;;
    10) echo "[merge-and-hook] ERROR: PR #$pr on $repo is authored by '$author', who is outside the trust set. Refusing to merge; labels do not change this." >&2 ;;
    *) echo "[merge-and-hook] ERROR: the trust-set check itself failed (exit $rc), so PR #$pr by '$author' cannot be shown to be trusted. Refusing to merge." >&2 ;;
  esac
  [[ "$rc" -eq 0 ]]
}

# The private repository carries only the overlay beside the public tree; a
# product change on it would be overwritten or block the next sync.
_pm_overlay_only() {
  local root="$1" pr="$2" repo="$3" files rec path outside="" count=0 cap=3000
  if ! pp_overlay_load "$root/$PP_OVERLAY_PATH"; then
    echo "[merge-and-hook] ERROR: cannot tell which paths of PR #$pr are overlay: $PP_ERR. Refusing to merge a private PR without the overlay list." >&2
    return 1
  fi
  # F is a changed file, P the previous name of a rename. A line with neither
  # (a name with a newline in it) cannot be checked and refuses.
  if ! files="$(gh api "repos/${repo}/pulls/${pr}/files" --paginate \
      --jq '.[] | ("F:" + .filename), (if .previous_filename then "P:" + .previous_filename else empty end)' 2>/dev/null)"; then
    echo "[merge-and-hook] ERROR: could not read the changed files of PR #$pr on $repo. Refusing to merge a private PR whose paths cannot be checked." >&2
    return 1
  fi
  while IFS= read -r rec; do
    [[ -z "$rec" ]] && continue
    case "$rec" in
      F:*) count=$((count + 1)); path="${rec#F:}" ;;
      P:*) path="${rec#P:}" ;;
      *) echo "[merge-and-hook] ERROR: the changed-file list of PR #$pr holds a path that cannot be read line by line. Refusing to merge." >&2
         return 1 ;;
    esac
    pp_is_overlay "$path" || outside+="  $path"$'\n'
  done <<<"$files"
  if [[ "$count" -eq 0 ]]; then
    echo "[merge-and-hook] ERROR: PR #$pr lists no changed file, so it cannot be shown to be overlay-only. Refusing to merge." >&2
    return 1
  fi
  # GitHub lists at most this many files, so a full list may be a cut one.
  if [[ "$count" -ge "$cap" ]]; then
    echo "[merge-and-hook] ERROR: PR #$pr changes $count files, which reaches GitHub's $cap-file listing cap, so it cannot be shown to be overlay-only. Split it. Refusing to merge." >&2
    return 1
  fi
  if [[ -n "$outside" ]]; then
    echo "[merge-and-hook] ERROR: private PR #$pr changes paths outside the overlay list:" >&2
    printf '%s' "$outside" >&2
    echo "[merge-and-hook] Product changes go to the public repository; split this PR. Refusing to merge." >&2
    return 1
  fi
  echo "[merge-and-hook] PR #$pr touches only overlay paths."
}

pm_merge_guards() {
  local root="$1" pr="$2" repo="$3" plane="$4" state=0
  _pm_mirror_state "$root" || state=$?
  [[ "$state" -ne 1 ]] || return 0
  [[ "$state" -eq 0 ]] || return 1
  case "$plane" in
    code) _pm_author_trusted "$pr" "$repo" ;;
    discussion) _pm_overlay_only "$root" "$pr" "$repo" ;;
    *) echo "[merge-and-hook] ERROR: PR #$pr resolved to no known plane. Refusing to merge." >&2
       return 1 ;;
  esac
}
