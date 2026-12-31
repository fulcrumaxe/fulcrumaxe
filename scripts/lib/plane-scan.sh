#!/usr/bin/env bash
# scripts/lib/plane-scan.sh — what is checked before something leaves a private
# checkout for the public repository.
#
#   plane-scan.sh commit <sha> <base-sha>   the lines the commit adds
#   plane-scan.sh text <label>=<file> ...   published text (title, body, message)
#   plane-scan.sh push <sha>                for code-plane-pr.sh: "commit" against
#                                           the parent, only when the project
#                                           mirrors (plane_mirror); else nothing
#
# Checks: no path on the private list (commit, in a project that mirrors),
# merge-conflict markers (commit), the forbidden-identifier rules, and
# the project's own scan if config.json names one in "plane_mirror_scan_hook"
# (a path inside the project, run with --commit SHA --base SHA, or --text
# label=file ...). A scan that is missing or cannot run refuses.
# Exit 0 clean, 5 refused.

_PS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/plane-parity.sh
source "$_PS_LIB_DIR/plane-parity.sh"

_ps_err() { echo "plane-scan: $1" >&2; }

# Raw conflict markers on added lines: names file and line, never the content.
# Inside a hunk every "+"/"-" line is content, so an added "++ /dev/null" is not
# taken for a file header.
_ps_conflict_markers() {
  local out
  out="$(git -c core.quotepath=off diff --no-color --no-ext-diff --unified=0 --no-renames "$2" "$1" | awk '
    ro > 0 || rn > 0 {
      c = substr($0,1,1)
      if (c == "+") {
        l=substr($0,2); sub(/\r$/,"",l)
        if (f != "" && (l ~ /^(<<<<<<<|>>>>>>>)( |$)/ || l == "=======")) print f ":" n
        n++; rn--
      } else if (c == "-") ro--
      else if (c == " ") { ro--; rn--; n++ }
      next
    }
    /^diff --git / { f=""; next }
    /^\+\+\+ / { f=substr($0,7); if ($0 == "+++ /dev/null") f=""; next }
    /^@@ / { o=$2; s=$3; sub(/^-/,"",o); sub(/^\+/,"",s)
             ro=split(o,b,",") > 1 ? b[2]+0 : 1
             m=split(s,a,","); n=a[1]+0; rn=(m > 1) ? a[2]+0 : 1; next }
  ')" || { _ps_err "could not read the diff for conflict markers — refusing"; return 5; }
  if [[ -n "$out" ]]; then
    _ps_err "merge-conflict markers on added lines (file:line, content not shown):"
    printf '%s\n' "$out" | head -n 40 | sed 's/^/    /' >&2
    return 5
  fi
}

# A path on the private list (scripts/ci/publish-denylist.local, the list the
# parity check uses) never goes out, whatever it holds. Case is ignored. A list
# that is missing, empty or malformed refuses.
_ps_private_paths() {
  local root path entry lower hit=0 listed
  pp_mirror_on || return 0
  root="$(fx_own_project_root)"
  pp_overlay_load "$root/$PP_OVERLAY_PATH" || { _ps_err "$PP_ERR — refusing"; return 5; }
  listed="$(mktemp)" || return 5
  if ! git diff --name-only -z --no-renames "$2" "$1" >"$listed"; then
    rm -f "$listed"
    _ps_err "could not list what the commit changes — refusing"
    return 5
  fi
  while IFS= read -r -d '' path; do
    lower="${path,,}"
    for entry in ${PP_OVERLAY_EXACT[@]+"${PP_OVERLAY_EXACT[@]}"}; do
      [[ "$lower" == "${entry,,}" ]] && { _ps_err "private path, never published: $path"; hit=5; }
    done
    for entry in ${PP_OVERLAY_PREFIXES[@]+"${PP_OVERLAY_PREFIXES[@]}"}; do
      [[ "$lower" == "${entry,,}"* ]] && { _ps_err "private path, never published: $path"; hit=5; }
    done
  done <"$listed"
  rm -f "$listed"
  return "$hit"
}

# _ps_run <what> <command...> — show a scan's output when it refuses; of a
# passing one only its "WARNING: " lines.
_ps_run() {
  local what="$1" out rc=0
  shift
  out="$("$@" 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    printf '%s\n' "$out" | grep '^WARNING: ' | sed 's/^/plane-scan: /' >&2
    return 0
  fi
  _ps_err "$what FAILED (exit $rc):"
  printf '%s\n' "$out" | head -n 40 | sed 's/^/    /' >&2
  return 5
}

# _ps_scan <scanner arguments> — the identifier rules, then the project's hook.
_ps_scan() {
  local root hook scanner="$_PS_LIB_DIR/../check-forbidden-identifiers.sh"
  [[ -f "$scanner" ]] || { _ps_err "the identifier scanner is missing — refusing"; return 5; }
  _ps_run "forbidden-identifier scan" bash "$scanner" "$@" || return 5
  _pp_load_resolvers
  root="$(fx_own_project_root)"
  hook="$(_repo_config_field plane_mirror_scan_hook)"
  [[ -n "$hook" ]] || return 0
  if ! _pp_path_ok "$hook" || [[ ! -f "$root/$hook" ]]; then
    _ps_err "plane_mirror_scan_hook is set but is not a file inside the project — refusing"
    return 5
  fi
  _ps_run "the project's own scan ($hook)" env -u GH_TOKEN -u GITHUB_TOKEN bash "$root/$hook" "$@"
}

ps_main() {
  local mode="${1:-}" sha base spec
  [[ $# -gt 0 ]] && shift
  case "$mode" in
    push)
      pp_mirror_on || return 0
      sha="${1:?sha}"
      base="$(git rev-parse -q --verify "${sha}^")" || { _ps_err "the commit has no parent — refusing"; return 5; }
      set -- "$sha" "$base"
      ;&
    commit)
      sha="$(git rev-parse -q --verify "${1:?sha}^{commit}")" || { _ps_err "cannot resolve the commit — refusing"; return 5; }
      base="$(git rev-parse -q --verify "${2:?base}^{commit}")" || { _ps_err "cannot resolve the base — refusing"; return 5; }
      _ps_private_paths "$sha" "$base" || return 5
      _ps_conflict_markers "$sha" "$base" || return 5
      _ps_scan --commit "$sha" --base "$base" || return 5
      # The commit message is published with it.
      spec="$(mktemp)" || return 5
      git log -1 --format=%B "$sha" >"$spec"
      local rc=0
      _ps_scan --text "commit-message=$spec" || rc=$?
      rm -f "$spec"
      return "$rc"
      ;;
    text)
      [[ $# -gt 0 ]] || { _ps_err "text: nothing to scan"; return 5; }
      local -a args=()
      for spec in "$@"; do args+=(--text "$spec"); done
      _ps_scan "${args[@]}"
      ;;
    *)
      echo "usage: plane-scan.sh commit <sha> <base> | text <label>=<file>... | push <sha>" >&2
      return 5
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -uo pipefail
  # Read history as it is: replace refs and grafts can give a commit other parents.
  export GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null
  ps_main "$@"
  exit $?
fi
