#!/usr/bin/env bash
# scripts/lib/plane-scan.sh — what is checked before something leaves a private
# checkout for the public repository.
#
#   plane-scan.sh commit <sha> <base-sha>   what the commit adds
#   plane-scan.sh text <label>=<file> ...   published text (title, body, message)
#   plane-scan.sh push <sha> [<branch>]     for code-plane-pr.sh: "commit" against
#                                           the parent plus the branch name, only
#                                           when the project mirrors
#                                           (plane_mirror); else nothing
#
# Checks of a commit: in a project that mirrors, nothing added or changed on the
# private list (deleting is allowed: that is how a leaked file is taken out), no
# copy of a private file's content and no change to the project's scan hook;
# always merge-conflict markers, then the forbidden-identifier rules and the
# project's own scan over the added lines, the commit message, the changed file
# names and the whole commit header. The own scan is the script config.json
# names in "plane_mirror_scan_hook" (a path inside the project, run with --commit
# SHA --base SHA, or --text label=file ...), with a time limit
# (PLANE_SCAN_HOOK_TIMEOUT seconds, 300). A check that is missing or cannot run
# refuses.
# Exit 0 clean, 5 refused.

_PS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/plane-parity.sh
source "$_PS_LIB_DIR/plane-parity.sh"

_ps_err() { echo "plane-scan: $1" >&2; }

# What a commit changes is read with plumbing and fixed options, so that no
# personal git setting (prefixes, textconv, external diff, diff.relative) can
# show the checks something else than what gets pushed.
_PS_DIFF=(-c core.quotepath=off diff-tree -r --no-renames --no-relative --no-textconv
  --no-ext-diff --no-color --ignore-submodules=none)
_PS_MAX_BYTES=8000000

# Raw conflict markers on added lines: names file and line, never the content.
# Inside a hunk every "+"/"-" line is content, so an added "++ /dev/null" is not
# taken for a file header.
_ps_conflict_markers() {
  local out
  out="$(git "${_PS_DIFF[@]}" -p --unified=0 --src-prefix=a/ --dst-prefix=b/ "$2" "$1" | LC_ALL=C awk '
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

# _ps_is_private <path> — on the private list (case ignored). The list itself is
# private whether it names itself or not. The list must be loaded.
_ps_is_private() {
  local lower="${1,,}" entry
  [[ "$lower" == "${PP_OVERLAY_PATH,,}" ]] && return 0
  for entry in ${PP_OVERLAY_EXACT[@]+"${PP_OVERLAY_EXACT[@]}"}; do
    [[ "$lower" == "${entry,,}" ]] && return 0
  done
  for entry in ${PP_OVERLAY_PREFIXES[@]+"${PP_OVERLAY_PREFIXES[@]}"}; do
    # A folder entry also covers a plain file or link of the folder's name.
    [[ "$lower" == "${entry,,}"* || "$lower/" == "${entry,,}" ]] && return 0
  done
  return 1
}

# _ps_private_blobs — fills the caller's `private` map (blob to path) with the
# content of the private files, in the checkout and on the private main.
_ps_private_blobs() {
  local root ref rec path blob listed
  root="$(fx_own_project_root)"
  pp_overlay_load "$root/$PP_OVERLAY_PATH" || { _ps_err "$PP_ERR — refusing"; return 5; }
  listed="$(mktemp)" || return 5
  for ref in HEAD "refs/remotes/${PP_PRIVATE_REMOTE:-origin}/${PP_PRIVATE_BRANCH:-main}"; do
    git rev-parse -q --verify "$ref^{commit}" >/dev/null || continue
    git ls-tree -r -z --full-tree "$ref" >"$listed" || { rm -f "$listed"; _ps_err "cannot list $ref — refusing"; return 5; }
    while IFS= read -r -d '' rec; do
      path="${rec#*$'\t'}"
      _ps_is_private "$path" || continue
      blob="${rec%%$'\t'*}"
      private["${blob##* }"]="$path"
    done <"$listed"
  done
  rm -f "$listed"
}

# _ps_text_copies <label>=<file>... — a title or body that is a private file,
# byte for byte, is refused like a file that is one.
_ps_text_copies() {
  local -A private=()
  local spec blob empty
  _ps_private_blobs || return 5
  empty="$(git hash-object -t blob /dev/null)"
  for spec in "$@"; do
    blob="$(git hash-object --no-filters -- "${spec#*=}")" || { _ps_err "cannot read ${spec%%=*} — refusing"; return 5; }
    if [[ "$blob" != "$empty" && -n "${private[$blob]:-}" ]]; then
      _ps_err "${spec%%=*} holds the content of the private file ${private[$blob]} — refusing"
      return 5
    fi
  done
}

# _ps_changed_paths <sha> <base> — in a mirroring project: nothing added or
# changed on the private list, no copy of a private file, no change to the scan
# hook. A list that is missing, empty or malformed refuses.
_ps_changed_paths() {
  local sha="$1" base="$2" meta path rec blob status hook listed hit=0
  local -A private=() public=()
  _ps_private_blobs || return 5
  hook="$(_repo_config_field plane_mirror_scan_hook)"
  listed="$(mktemp)" || return 5
  # What the public repository already has is no secret.
  git ls-tree -r -z --full-tree "$base" >"$listed" || { rm -f "$listed"; _ps_err "cannot list the base — refusing"; return 5; }
  while IFS= read -r -d '' rec; do
    blob="${rec%%$'\t'*}"
    public["${blob##* }"]=1
  done <"$listed"
  public["$(git hash-object -t blob /dev/null)"]=1
  if ! git "${_PS_DIFF[@]}" --raw -z --no-abbrev "$base" "$sha" >"$listed"; then
    rm -f "$listed"
    _ps_err "could not list what the commit changes — refusing"
    return 5
  fi
  local mode size
  while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    read -r _ mode _ blob status <<<"$meta"
    if [[ "$status" != D ]]; then
      if [[ "$path" == *[[:cntrl:]]* || "$path" == *'"'* || "$path" == *'\'* ]]; then
        _ps_err "a path with a quote, backslash or control character cannot be scanned reliably — refusing: $(printf '%q' "$path")"
        hit=5
      fi
      if [[ "/${path,,}/" == */.git/* ]]; then
        _ps_err "a path inside .git is never published: $path"
        hit=5
      fi
      # Too large to scan: refused before any scan reads it.
      if [[ "$mode" != 160000 ]]; then
        size="$(git cat-file -s "$blob")" || { _ps_err "cannot read $path — refusing"; hit=5; size=0; }
        if [[ "$size" -gt "$_PS_MAX_BYTES" ]]; then
          _ps_err "$path is over $_PS_MAX_BYTES bytes and cannot be scanned — refusing"
          hit=5
        fi
      fi
    fi
    if [[ -n "$hook" && "${path,,}" == "${hook,,}" ]]; then
      _ps_err "the commit changes the project's own scan ($hook), which would then check itself — refusing"
      hit=5
    fi
    if [[ "$status" == D ]]; then
      if _ps_is_private "$path"; then
        _ps_err "note: $path is on the private list and is deleted here; the public repository's history still holds it"
      fi
      continue
    fi
    if _ps_is_private "$path"; then
      _ps_err "private path, never published: $path"
      hit=5
    fi
    if [[ -n "${private[$blob]:-}" && -z "${public[$blob]:-}" ]]; then
      _ps_err "$path holds the content of the private file ${private[$blob]} — refusing"
      hit=5
    fi
  done <"$listed"
  rm -f "$listed"
  return "$hit"
}

# _ps_run <what> <command...> — show a scan's output when it refuses; of a
# passing one only its "WARNING: " lines. The output goes to a file, so that a
# process the command leaves behind cannot keep this waiting.
_ps_run() {
  local what="$1" out rc=0
  shift
  out="$(mktemp)" || return 5
  "$@" >"$out" 2>&1 </dev/null || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    LC_ALL=C grep -a '^WARNING: ' "$out" | sed 's/^/plane-scan: /' >&2
    rm -f "$out"
    return 0
  fi
  _ps_err "$what FAILED (exit $rc):"
  head -n 40 "$out" | sed 's/^/    /' >&2
  rm -f "$out"
  return 5
}

# _ps_no_hook_ok <root> — 0 when this checkout names no scan of its own and that
# can be believed; 5 when the value is not a path, or the default branch names a
# scan this checkout has lost.
_ps_no_hook_ok() {
  local root="$1" file="$1/.autonomous-team/config.json" here=none committed theirs
  if [[ -f "$file" ]]; then
    here="$(_pp_config_state plane_mirror_scan_hook str <"$file")" ||
      { _ps_err "config.json cannot be read, so the project's scan is unknown — refusing"; return 5; }
  fi
  [[ "$here" != bad ]] || { _ps_err "plane_mirror_scan_hook in config.json is not a string — refusing"; return 5; }
  [[ "$here" == none ]] || return 0
  if committed="$(_pp_committed_config "$root")" &&
     theirs="$(_pp_config_state plane_mirror_scan_hook str <<<"$committed")"; then
    [[ "$theirs" == none ]] ||
      { _ps_err "the default branch's config.json names a scan (plane_mirror_scan_hook) and this checkout's does not — refusing; bring the checkout up to date"; return 5; }
  elif _pp_two_repos "$root"; then
    _ps_err "the default branch's config.json cannot be read (fetch origin), so it is not known whether this project has a scan of its own — refusing"
    return 5
  fi
}

# _ps_scan <scanner arguments> — the identifier rules, then the project's hook.
_ps_scan() {
  local root hook limit="${PLANE_SCAN_HOOK_TIMEOUT:-300}" scanner="$_PS_LIB_DIR/../check-forbidden-identifiers.sh"
  [[ -f "$scanner" ]] || { _ps_err "the identifier scanner is missing — refusing"; return 5; }
  _ps_run "forbidden-identifier scan" bash "$scanner" "$@" || return 5
  _pp_load_resolvers
  root="$(fx_own_project_root)"
  _ps_no_hook_ok "$(_repo_project_root)" || return 5
  hook="$(_repo_config_field plane_mirror_scan_hook)"
  [[ -n "$hook" ]] || return 0
  if ! _pp_path_ok "$hook" || [[ ! -f "$root/$hook" ]]; then
    _ps_err "plane_mirror_scan_hook is set but is not a file inside the project — refusing"
    return 5
  fi
  [[ "$limit" =~ ^[1-9][0-9]{0,3}$ ]] || limit=300
  command -v timeout >/dev/null 2>&1 || { _ps_err "no timeout command to limit the project's scan — refusing"; return 5; }
  _ps_run "the project's own scan ($hook, time limit ${limit} s)" \
    env -u GH_TOKEN -u GITHUB_TOKEN timeout -k 5 "$limit" bash "$root/$hook" "$@"
}

# _ps_commit <sha> <base> <mirroring 0|1> [<branch>] — every check of a commit.
_ps_commit() {
  local sha="$1" base="$2" branch="${4:-}" dir rc=0
  local -a texts
  if [[ "$3" -eq 0 ]]; then
    _ps_changed_paths "$sha" "$base" || return 5
  fi
  _ps_conflict_markers "$sha" "$base" || return 5
  _ps_scan --commit "$sha" --base "$base" || return 5
  # Published with it: the message, the file names, who made it, the branch.
  dir="$(mktemp -d)" || return 5
  git cat-file commit "$sha" | sed '1,/^$/d' >"$dir/message"
  git cat-file commit "$sha" | sed '/^$/q' >"$dir/header"
  git "${_PS_DIFF[@]}" --name-only "$base" "$sha" >"$dir/names" || rc=5
  texts=(--text "commit-message=$dir/message" --text "commit-header=$dir/header" --text "file-names=$dir/names")
  if [[ -n "$branch" ]]; then
    printf '%s\n' "$branch" >"$dir/branch"
    texts+=(--text "branch-name=$dir/branch")
  fi
  [[ "$rc" -ne 0 ]] || _ps_scan "${texts[@]}" || rc=$?
  rm -rf "$dir"
  return "$rc"
}

ps_main() {
  local mode="${1:-}" sha base spec branch="" mirror=0
  [[ $# -gt 0 ]] && shift
  pp_push_mirror || mirror=$?
  [[ "$mirror" -ne 2 ]] || return 5
  case "$mode" in
    push)
      [[ "$mirror" -eq 0 ]] || return 0
      sha="${1:?sha}"
      branch="${2:-}"
      # Names that could be taken for the public default branch or a full ref.
      case "$branch" in
        main|master|HEAD|-*|refs/*|*/main|*/master)
          _ps_err "refusing to push to '$branch'"
          return 5 ;;
      esac
      base="$(git rev-parse -q --verify "${sha}^")" || { _ps_err "the commit has no parent — refusing"; return 5; }
      set -- "$sha" "$base"
      ;&
    commit)
      sha="$(git rev-parse -q --verify "${1:?sha}^{commit}")" || { _ps_err "cannot resolve the commit — refusing"; return 5; }
      base="$(git rev-parse -q --verify "${2:?base}^{commit}")" || { _ps_err "cannot resolve the base — refusing"; return 5; }
      _ps_commit "$sha" "$base" "$mirror" "$branch"
      ;;
    text)
      [[ $# -gt 0 ]] || { _ps_err "text: nothing to scan"; return 5; }
      local -a args=()
      for spec in "$@"; do args+=(--text "$spec"); done
      [[ "$mirror" -ne 0 ]] || _ps_text_copies "$@" || return 5
      _ps_scan "${args[@]}"
      ;;
    *)
      echo "usage: plane-scan.sh commit <sha> <base> | text <label>=<file>... | push <sha> [<branch>]" >&2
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
