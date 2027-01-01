#!/usr/bin/env bash
# scripts/lib/plane-parity.sh — check that a private main is still a public
# code-plane main plus a private overlay.
#
# This is for a "mirror" setup only: the private repository's main is always the
# public tree + the overlay. It is off unless .autonomous-team/config.json says
# "plane_mirror": true AND "code_repo" names the public repository. A code_repo
# alone is not enough: two repositories with unrelated trees are also a setup.
#
# "Overlay" is whatever scripts/ci/publish-denylist.local of the private tree
# lists. A missing or malformed list is an error, never "no overlay".
#
# Usage (execute):
#   plane-parity.sh check [opts]   exit 0 iff (private tree minus overlay) ==
#                                  (public tree). Read-only; fetches nothing.
#   plane-parity.sh sync  [opts]   fetch both remotes, then push to private
#                                  main a merge commit whose tree is the public
#                                  non-overlay entries + the private overlay
#                                  entries. Plumbing only: the checkout, its
#                                  index and its HEAD are never touched.
# Options (each also settable through the environment variable shown):
#   --private-remote R  PP_PRIVATE_REMOTE (default origin)
#   --private-branch B  PP_PRIVATE_BRANCH (default main)
#   --public-remote R   PP_PUBLIC_REMOTE  (default code-plane)
#   --public-branch B   PP_PUBLIC_BRANCH  (default main)
#   --overlay-file F    PP_OVERLAY_FILE   (default: the list as committed at
#                                          the private ref)
#
# Exit codes:
#   0  in parity (check) / synced and re-checked clean (sync)
#   1  the trees differ; the differing paths are printed
#   2  usage or environment error: mirroring is off, a missing remote or ref, a
#      missing or malformed overlay list, git failure, or the private and public
#      remote being the same repository (name, URL, or the configured code_repo)
#   3  sync refused: private main's non-overlay tree differs from the public
#      tree at the last sync. Nothing was changed.
#   4  sync: the push was rejected twice (once, then again after a refetch)
#   5  sync refused: the configured sync hook (see _pp_sync_hook) failed
#
# Sourceable: `source plane-parity.sh` defines the pp_* functions only (no
# option changes, no side effects).
#
# Overlay list format: one entry per line, <path><TAB><authority>. A path
# ending in "/" is a prefix; any other path is exact. No globs. A line whose
# first non-blank character is "#" is a comment; blank lines are skipped.
# Anything else malformed (no tab, empty field, a third field, a glob
# character, an absolute path, "." / ".." segments) is an error.

_PP_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PP_OVERLAY_PATH="scripts/ci/publish-denylist.local"
PP_OVERLAY_PREFIXES=()
PP_OVERLAY_EXACT=()
PP_OVERLAY_LOADED=0
PP_ERR=""

_pp_err() { echo "plane-parity: $*" >&2; }

_pp_load_resolvers() {
  if ! declare -F fx_own_project_root >/dev/null 2>&1; then
    # shellcheck source=scripts/lib/project-root.sh
    source "$_PP_LIB_DIR/project-root.sh"
  fi
  if ! declare -F _repo_config_field >/dev/null 2>&1; then
    # shellcheck source=scripts/lib/repo-resolve.sh
    source "$_PP_LIB_DIR/repo-resolve.sh"
  fi
}

# pp_mirror_on — 0 iff config.json has "plane_mirror": true (the JSON boolean,
# not a string) and a non-empty "code_repo". Anything unreadable is off.
pp_mirror_on() {
  _pp_load_resolvers
  local root code_repo
  root="$(fx_own_project_root)"
  python3 -I -c '
import json, sys
try:
    with open(sys.argv[1]) as f:
        sys.exit(0 if json.load(f).get("plane_mirror") is True else 1)
except (OSError, ValueError, AttributeError):
    sys.exit(1)
' "$root/.autonomous-team/config.json" || return 1
  code_repo="$(_repo_config_field code_repo)"
  [[ -n "${code_repo//[[:space:]]/}" ]]
}

# _pp_config_mirror <config.json> — 0 it says "plane_mirror": true, 1 it does
# not (or there is no such file), 2 that cannot be known; says why and where.
_pp_config_mirror() {
  python3 -I -c '
import json, os, sys
path = sys.argv[1]
def refuse(why):
    print(f"ERROR: {path} {why}. Fix the file; until then it is not known whether this project mirrors a public repository.", file=sys.stderr)
    sys.exit(2)
if not os.path.exists(path):
    sys.exit(1)
twice = []
def pairs(items):
    said = [v for k, v in items if k == "plane_mirror"]
    if len(said) > 1 and any(v is not False for v in said):
        twice.append(True)
    return dict(items)
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f, object_pairs_hook=pairs)
except json.JSONDecodeError as e:
    refuse(f"is not valid JSON: line {e.lineno}, column {e.colno} ({e.msg})")
except (OSError, UnicodeDecodeError) as e:
    refuse(f"cannot be read ({type(e).__name__})")
if not isinstance(data, dict):
    refuse("does not hold a JSON object")
if twice:
    refuse("names \"plane_mirror\" more than once and not every time as false")
value = data.get("plane_mirror", False)
if not isinstance(value, bool):
    refuse("has a \"plane_mirror\" that is neither true nor false")
sys.exit(0 if value else 1)
' "$1"
}

# A checkout's config.json may be stale or half edited, so the checks that a
# missing key would switch off also ask the one committed on the default branch.

# _pp_committed_config <root> — prints that config.json, or {} when the branch
# has no such file. rc 1 when there is no default branch or it cannot be read.
_pp_committed_config() {
  local root="$1" ref listed
  for ref in origin/HEAD origin/main origin/master ""; do
    [[ -z "$ref" ]] || ! _fx_git -C "$root" rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1 || break
  done
  [[ -n "$ref" ]] || return 1
  # A path inside the branch's tree, not one on disk.
  local dir=".autonomous-team"
  listed="$(_fx_git -C "$root" ls-tree --name-only "$ref" -- "$dir/config.json" 2>/dev/null)" || return 1
  [[ -n "$listed" ]] || { echo '{}'; return 0; }
  _fx_git -C "$root" show "$ref:$dir/config.json" 2>/dev/null
}

# _pp_config_state <key> <str|bool> — a config.json on stdin: prints "none" (the
# key is missing, "" or false), "on", or "bad" (there with another type). rc 1
# when it is not a JSON object.
_pp_config_state() {
  python3 -I -c '
import json, sys
try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
key, kind = sys.argv[1], {"str": str, "bool": bool}[sys.argv[2]]
if key not in data:
    print("none")
elif not isinstance(data[key], kind):
    print("bad")
else:
    print("on" if data[key] else "none")
' "$1" "$2"
}

# _pp_two_repos <root> — 0 when config.json or project.json names a code_repo
# and a private repository that is another one.
_pp_two_repos() {
  python3 -I -c '
import json, sys
def load(path):
    try:
        with open(path) as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}
def first(*pairs):
    for data, key in pairs:
        value = data.get(key)
        if isinstance(value, str) and value.strip():
            return value.strip().lower()
    return ""
c, p = load(sys.argv[1]), load(sys.argv[2])
code = first((c, "code_repo"), (p, "code_repo"))
private = first((c, "discussion_repo"), (c, "repo"), (p, "discussion_repo"), (p, "repo"))
sys.exit(0 if code and private and code != private else 1)
' "$1/.autonomous-team/config.json" "$1/.autonomous-team/project.json"
}

# pp_push_mirror — does the project this push comes from mirror? Asked for what
# leaves the checkout, so more than the engine's own config.json is read: the
# one of the current worktree, of its main checkout and the file
# AUTONOMOUS_TEAM_CONFIG names. Any of them can switch the checks on; none can
# switch them off for another. Off in all of them is believed only when the
# default branch's config.json does not have it on either.
#   0  mirrors
#   1  does not
#   2  refuse: plane_mirror is not true or false, a config cannot be read, the
#      default branch has it on and no checkout does, a project with two
#      repositories has no readable answer there, or the engine running is
#      another project's than the one pushed from.
pp_push_mirror() {
  _pp_load_resolvers
  local own top common main="" rc=0 theirs ours
  own="$(fx_own_project_root)"
  top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  common="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
  [[ "$common" == */.git ]] && main="${common%/.git}"
  local file on=1
  for file in "$own/.autonomous-team/config.json" "${top:+$top/.autonomous-team/config.json}" \
    "${main:+$main/.autonomous-team/config.json}" "${AUTONOMOUS_TEAM_CONFIG:-}"; do
    [[ -n "$file" ]] || continue
    rc=0
    _pp_config_mirror "$file" || rc=$?
    [[ "$rc" -le 1 ]] || return 2
    [[ "$rc" -eq 0 ]] && on=0
  done
  if [[ "$on" -ne 0 ]]; then
    local at="${top:-$own}" committed said=""
    if committed="$(_pp_committed_config "$at")"; then
      said="$(_pp_config_state plane_mirror bool <<<"$committed")" || said=""
    fi
    case "$said" in
      none) return 1 ;;
      on)
        _pp_err "the default branch's config.json has plane_mirror on and the checkout at $at does not — refusing; bring the checkout up to date"
        return 2 ;;
    esac
    _pp_two_repos "$at" || return 1
    _pp_err "this project has two repositories and plane_mirror in the default branch's config.json cannot be read (fetch origin; it must be true or false) — refusing"
    return 2
  fi
  ours="$(_fx_git -C "$own" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
  theirs="$common"
  if [[ -z "$ours" || "$ours" != "$theirs" ]]; then
    _pp_err "the engine running here belongs to $own, not to the repository being pushed from — refusing; run the project's own copy"
    return 2
  fi
}

# _pp_path_ok <path> — a literal repo-relative path or prefix: no glob or
# backslash characters, not absolute, no "." / ".." / empty segments, no
# leading or trailing blanks.
_pp_path_ok() {
  local p="$1"
  case "$p" in
    *'*'*|*'?'*|*'['*|*']'*|*'\'*|/*|*//*|./*|*/./*|*/.|.|../*|*/../*|*/..|..) return 1 ;;
  esac
  [[ "$p" == "${p#"${p%%[![:space:]]*}"}" && "$p" == "${p%"${p##*[![:space:]]}"}" ]]
}

# pp_overlay_parse — read the list on stdin into PP_OVERLAY_*. Returns 1 and
# sets PP_ERR on the first malformed line, and on a list with no entry: an
# empty list is never read as "no overlay".
pp_overlay_parse() {
  PP_OVERLAY_PREFIXES=()
  PP_OVERLAY_EXACT=()
  PP_OVERLAY_LOADED=0
  PP_ERR=""
  local line n=0 path auth stripped
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    stripped="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$stripped" || "$stripped" == \#* ]] && continue
    if [[ "$line" != *$'\t'* ]]; then
      PP_ERR="overlay list line $n is malformed (expected <path><TAB><authority>): $line"
      return 1
    fi
    path="${line%%$'\t'*}"
    auth="${line#*$'\t'}"
    if [[ "$auth" == *$'\t'* ]]; then
      PP_ERR="overlay list line $n is malformed (more than two tab-separated fields): $line"
      return 1
    fi
    if [[ -z "${path//[[:space:]]/}" || -z "${auth//[[:space:]]/}" ]]; then
      PP_ERR="overlay list line $n is malformed (empty path or authority): $line"
      return 1
    fi
    if ! _pp_path_ok "$path"; then
      PP_ERR="overlay list line $n is malformed (globs, backslashes, absolute or dotted paths and surrounding blanks are not allowed): $line"
      return 1
    fi
    if [[ "$path" == */ ]]; then
      PP_OVERLAY_PREFIXES+=("$path")
    else
      PP_OVERLAY_EXACT+=("$path")
    fi
  done
  if [[ ${#PP_OVERLAY_PREFIXES[@]} -eq 0 && ${#PP_OVERLAY_EXACT[@]} -eq 0 ]]; then
    PP_ERR="overlay list has no entries — refusing to treat that as 'no overlay'"
    return 1
  fi
  PP_OVERLAY_LOADED=1
  return 0
}

# pp_overlay_load <file> — parse a list from disk. Missing file -> return 1.
pp_overlay_load() {
  local f="$1"
  if [[ ! -f "$f" ]]; then
    PP_OVERLAY_LOADED=0
    PP_ERR="overlay list not found: $f (plane parity needs it)"
    return 1
  fi
  pp_overlay_parse < "$f"
}

# pp_is_overlay <path> — 0 iff the path is covered by a loaded list. A caller
# that never loaded one gets 2, never a silent "not overlay".
pp_is_overlay() {
  local p="$1" e
  [[ "$PP_OVERLAY_LOADED" == "1" ]] || return 2
  for e in ${PP_OVERLAY_EXACT[@]+"${PP_OVERLAY_EXACT[@]}"}; do
    [[ "$p" == "$e" ]] && return 0
  done
  for e in ${PP_OVERLAY_PREFIXES[@]+"${PP_OVERLAY_PREFIXES[@]}"}; do
    [[ "$p" == "$e"* ]] && return 0
  done
  return 1
}

# _pp_ls <ref> — NUL-separated "<mode> <type> <sha>\t<path>" records of every
# blob/gitlink in the ref's tree.
_pp_ls() { git ls-tree -r -z "$1"; }

# _pp_filter <overlay|plain> — stdin/stdout: keep only the overlay (or only the
# non-overlay) records of an ls-tree -z stream. Prints NUL-terminated records.
_pp_filter() {
  local want="$1" rec path rc
  while IFS= read -r -d '' rec; do
    path="${rec#*$'\t'}"
    rc=0
    pp_is_overlay "$path" || rc=$?
    if [[ "$rc" -eq 2 ]]; then return 2; fi
    if [[ "$want" == "overlay" && "$rc" -eq 0 ]] || [[ "$want" == "plain" && "$rc" -eq 1 ]]; then
      printf '%s\0' "$rec"
    fi
  done
}

# _pp_tree_of_records — write a tree object from an ls-tree -z stream on stdin.
_pp_tree_of_records() {
  local idx rc=0
  idx="$(mktemp "${TMPDIR:-/tmp}/pp-index-XXXXXX")" || return 1
  rm -f "$idx"
  {
    local rec mode rest sha path
    while IFS= read -r -d '' rec; do
      mode="${rec%% *}"
      rest="${rec#* }"; rest="${rest#* }"
      sha="${rest%%$'\t'*}"
      path="${rest#*$'\t'}"
      printf '%s %s\t%s\0' "$mode" "$sha" "$path"
    done
  } | GIT_INDEX_FILE="$idx" git update-index -z --index-info || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    GIT_INDEX_FILE="$idx" git write-tree || rc=$?
  fi
  rm -f "$idx"
  return "$rc"
}

_pp_plain_tree_of() { _pp_ls "$1" | _pp_filter plain | _pp_tree_of_records; }

# _pp_url_slug <git url> — "owner/repo" of a GitHub-style remote URL; for any
# other URL the last two path components. Lower-cased.
_pp_url_slug() {
  # Whatever stands before an "@" may be a token: it is never kept or printed.
  local u="${1##*@}" repo owner
  u="${u%/}"
  u="${u%.git}"
  u="${u//://}"
  repo="${u##*/}"
  u="${u%/*}"
  owner="${u##*/}"
  printf '%s/%s' "$owner" "$repo" | tr '[:upper:]' '[:lower:]'
}

# _pp_url_host <git url> — the host it names, lower-cased; "local" for a path.
_pp_url_host() {
  local u="$1"
  case "$u" in
    file://*) u=local ;;
    # Path, query and fragment are cut off first: an "@" in them is not the
    # one before a host.
    *://*) u="${u#*://}"; u="${u%%/*}"; u="${u%%\?*}"; u="${u%%#*}"; u="${u##*@}"; u="${u%%:*}" ;;
    /*|./*|../*) u=local ;;
    # "host:path" as git reads it: no slash before the first colon.
    *:*) u="${u%%:*}"
         if [[ "$u" == */* ]]; then u=local; else u="${u##*@}"; fi ;;
    *) u=local ;;
  esac
  printf '%s' "$u" | tr '[:upper:]' '[:lower:]'
}

# _pp_on_host <remote> <url> — the same owner/name on another host is another
# repository. config.json "plane_mirror_host", github.com when unset.
_pp_on_host() {
  local want host
  want="$(_pp_slug_of_config plane_mirror_host)"
  host="$(_pp_url_host "$2")"
  [[ "$host" == "${want:-github.com}" ]] && return 0
  _pp_err "the remote '$1' is on $host, not on the configured host (${want:-github.com}; config.json plane_mirror_host) — refusing."
  return 2
}

# _pp_net <git arguments> — a git call that talks to a remote. It never asks for
# a password, in a terminal or in a window, and cannot hang the day or a merge
# (without a `timeout` command there is no time limit).
_pp_net() {
  local run=(env GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=true SSH_ASKPASS= SSH_ASKPASS_REQUIRE=never GCM_INTERACTIVE=never git "$@")
  command -v timeout >/dev/null 2>&1 && run=(timeout "${PP_NET_TIMEOUT:-120}" "${run[@]}")
  "${run[@]}"
}

_pp_fetch() { _pp_net fetch --quiet "$1"; }

# _pp_slug_of_config <key>... — the first of those keys that is set, in
# config.json, then in project.json (the two files pc_assert_mirror reads),
# lower-cased and without blanks.
_pp_slug_of_config() {
  local root file key value=""
  root="$(_repo_project_root)"
  for file in config project; do
    for key in "$@"; do
      value="$(_repo_json_field "$root/.autonomous-team/$file.json" "$key" | tr '[:upper:]' '[:lower:]')"
      value="${value//[[:space:]]/}"
      [[ -n "$value" ]] && break 2
    done
  done
  printf '%s' "$value"
}

# _pp_refuse_same_repo — the two remotes must be the two configured
# repositories, and every address a push to the private one would reach must be
# the private repository: private files must never reach the public one.
_pp_refuse_same_repo() {
  local priv_url pub_url priv_slug pub_slug code_repo discussion push_urls
  if [[ "$PP_PRIVATE_REMOTE" == "$PP_PUBLIC_REMOTE" ]]; then
    _pp_err "the private and public remote are the same ('$PP_PRIVATE_REMOTE') — refusing."
    return 2
  fi
  priv_url="$(git remote get-url "$PP_PRIVATE_REMOTE" 2>/dev/null)" || return 2
  pub_url="$(git remote get-url "$PP_PUBLIC_REMOTE" 2>/dev/null)" || return 2
  priv_slug="$(_pp_url_slug "$priv_url")"
  pub_slug="$(_pp_url_slug "$pub_url")"
  if [[ "$priv_url" == "$pub_url" || "$priv_slug" == "$pub_slug" ]]; then
    _pp_err "remotes '$PP_PRIVATE_REMOTE' and '$PP_PUBLIC_REMOTE' point at the same repository ($priv_slug) — refusing."
    return 2
  fi
  _pp_load_resolvers
  code_repo="$(_pp_slug_of_config code_repo)"
  discussion="$(_pp_slug_of_config discussion_repo repo)"
  if [[ -z "$code_repo" || -z "$discussion" || "$code_repo" == "$discussion" ]]; then
    _pp_err "config.json (or project.json) must name the private repository (discussion_repo or repo), and config.json a different code_repo — refusing."
    return 2
  fi
  if [[ "$pub_slug" != "$code_repo" ]]; then
    _pp_err "the public remote '$PP_PUBLIC_REMOTE' is $pub_slug, not the configured code_repo ($code_repo) — refusing."
    return 2
  fi
  if [[ "$priv_slug" != "$discussion" ]]; then
    _pp_err "the private remote '$PP_PRIVATE_REMOTE' is $priv_slug, not the configured private repository ($discussion) — refusing."
    return 2
  fi
  # A remote can push somewhere else than it fetches from (pushurl, several of
  # them, pushInsteadOf). --push --all lists where a push really goes.
  push_urls="$(git remote get-url --push --all "$PP_PRIVATE_REMOTE" 2>/dev/null)" || return 2
  if [[ -z "$push_urls" || "$push_urls" == *$'\n'* ]]; then
    _pp_err "the private remote '$PP_PRIVATE_REMOTE' has not exactly one push address — refusing."
    return 2
  fi
  if [[ "$(_pp_url_slug "$push_urls")" != "$discussion" ]]; then
    _pp_err "the private remote '$PP_PRIVATE_REMOTE' pushes to $(_pp_url_slug "$push_urls"), not to the configured private repository ($discussion) — refusing."
    return 2
  fi
  _pp_on_host "$PP_PUBLIC_REMOTE" "$pub_url" || return 2
  _pp_on_host "$PP_PRIVATE_REMOTE" "$priv_url" || return 2
  _pp_on_host "$PP_PRIVATE_REMOTE" "$push_urls" || return 2
}

# _pp_resolve_refs — set _PP_PRIV / _PP_PUB (full ref names), or fail with a
# message naming the missing remote/ref.
_pp_resolve_refs() {
  if ! git remote get-url "$PP_PRIVATE_REMOTE" >/dev/null 2>&1; then
    _pp_err "git remote '$PP_PRIVATE_REMOTE' is not configured — cannot find private main."
    return 2
  fi
  if ! git remote get-url "$PP_PUBLIC_REMOTE" >/dev/null 2>&1; then
    _pp_err "git remote '$PP_PUBLIC_REMOTE' is not configured — add it (git remote add $PP_PUBLIC_REMOTE <public repo url>) and fetch it."
    return 2
  fi
  _pp_refuse_same_repo || return 2
  _PP_PRIV="refs/remotes/$PP_PRIVATE_REMOTE/$PP_PRIVATE_BRANCH"
  _PP_PUB="refs/remotes/$PP_PUBLIC_REMOTE/$PP_PUBLIC_BRANCH"
  local r
  for r in "$_PP_PRIV" "$_PP_PUB"; do
    if ! git rev-parse --verify --quiet "$r^{commit}" >/dev/null; then
      _pp_err "ref $r does not exist — fetch it first (git fetch ${r#refs/remotes/}; the remote's branch must exist)."
      return 2
    fi
  done
}

# _pp_load_overlay_for_run — --overlay-file / PP_OVERLAY_FILE if given, else
# the list as committed at the private ref.
_pp_load_overlay_for_run() {
  if [[ -n "$PP_OVERLAY_FILE" ]]; then
    pp_overlay_load "$PP_OVERLAY_FILE" || { _pp_err "$PP_ERR"; return 2; }
    return 0
  fi
  local blob ref="${1:-$_PP_PRIV}"
  if ! blob="$(git cat-file blob "$ref:$PP_OVERLAY_PATH" 2>/dev/null)"; then
    _pp_err "overlay list $PP_OVERLAY_PATH not found at ${_PP_PRIV#refs/remotes/} (plane parity needs it and will not guess)."
    return 2
  fi
  pp_overlay_parse <<<"$blob" || { _pp_err "$PP_ERR"; return 2; }
}

pp_check() {
  _pp_resolve_refs || return 2
  _pp_load_overlay_for_run || return 2
  local priv_tree pub_tree diff
  priv_tree="$(_pp_plain_tree_of "$_PP_PRIV")" || { _pp_err "could not build the private tree"; return 2; }
  pub_tree="$(git rev-parse "$_PP_PUB^{tree}")" || return 2
  if [[ "$priv_tree" == "$pub_tree" ]]; then
    echo "planes in parity"
    return 0
  fi
  diff="$(git diff-tree -r --no-renames --name-only "$priv_tree" "$pub_tree")" || { _pp_err "git diff-tree failed"; return 2; }
  echo "planes differ (private main minus overlay vs ${_PP_PUB#refs/remotes/}):"
  printf '%s\n' "$diff"
  return 1
}

# _pp_sync_hook <tree> — print the tree to sync. A project may rebuild private
# files that are generated from public ones: config.json "plane_mirror_sync_hook"
# names a script of the checkout, run as `bash <script> <tree>`, which prints the
# tree to use. It may change overlay paths only. Named and missing, failing or
# saying anything else refuses (return 5); unnamed, the tree stays as it is.
_pp_sync_hook() {
  local tree="$1" root hook out rc=0 changed path
  _pp_load_resolvers
  root="$(fx_own_project_root)"
  hook="$(_repo_config_field plane_mirror_sync_hook)"
  if [[ -z "${hook//[[:space:]]/}" ]]; then
    printf '%s\n' "$tree"
    return 0
  fi
  if ! _pp_path_ok "$hook" || [[ ! -f "$root/$hook" ]]; then
    _pp_err "sync hook $hook is configured but is not a script inside the project; refusing to sync."
    return 5
  fi
  # The hook builds a tree and pushes nothing: it gets no GitHub token.
  local run=(env -u GH_TOKEN -u GITHUB_TOKEN bash "$root/$hook" "$tree")
  command -v timeout >/dev/null 2>&1 && run=(timeout "${PP_SYNC_HOOK_TIMEOUT:-300}" "${run[@]}")
  out="$("${run[@]}")" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    _pp_err "sync hook $hook exited $rc; refusing to sync."
    return 5
  fi
  if [[ ! "$out" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ || "$(git cat-file -t "$out" 2>/dev/null)" != "tree" ]]; then
    _pp_err "sync hook $hook did not print a tree; refusing to sync."
    return 5
  fi
  changed="$(git -c core.quotePath=false diff-tree -r --no-renames --name-only "$tree" "$out")" || return 5
  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    if ! pp_is_overlay "$path"; then
      _pp_err "sync hook $hook changed $path, which is not an overlay path; refusing to sync."
      return 5
    fi
  done <<<"$changed"
  printf '%s\n' "$out"
}

# _pp_sync_once — one attempt. Returns 0 synced, 1 post-push re-check differs,
# 2 error, 3 drift, 4 push rejected, 5 sync hook refused.
_pp_sync_once() {
  _pp_fetch "$PP_PRIVATE_REMOTE" || { _pp_err "fetch of $PP_PRIVATE_REMOTE failed or took too long; nothing was changed."; return 2; }
  _pp_fetch "$PP_PUBLIC_REMOTE" || { _pp_err "fetch of $PP_PUBLIC_REMOTE failed or took too long; nothing was changed."; return 2; }
  _pp_resolve_refs || return 2

  # Everything below reads these two commits, not the refs: what was checked is
  # what gets pushed.
  local priv_sha pub_sha priv_plain base base_tree clash
  priv_sha="$(git rev-parse "$_PP_PRIV^{commit}")" || return 2
  pub_sha="$(git rev-parse "$_PP_PUB^{commit}")" || return 2
  _pp_load_overlay_for_run "$priv_sha" || return 2
  priv_plain="$(_pp_plain_tree_of "$priv_sha")" || { _pp_err "could not build the private tree"; return 2; }

  clash="$(_pp_ls "$pub_sha" | _pp_filter overlay | tr '\0' '\n' | cut -f2-)" || return 2
  if [[ -n "$clash" ]]; then
    _pp_err "the public repository has paths that are on the private (overlay) list, so private main cannot hold both. Take them off the list or out of the public repository; nothing was changed:"
    printf '%s\n' "$clash" >&2
    return 2
  fi

  # The last sync point: the newest public commit private main already
  # contains. Before the first sync the two histories are unrelated, and the
  # point is the public root commit (the seed).
  if base="$(git merge-base "$priv_sha" "$pub_sha" 2>/dev/null)" && [[ -n "$base" ]]; then
    :
  else
    base="$(git rev-list --max-parents=0 "$pub_sha" | tail -n 1)"
  fi
  [[ -n "$base" ]] || { _pp_err "cannot find the last sync point on ${_PP_PUB#refs/remotes/}"; return 2; }
  base_tree="$(git rev-parse "$base^{tree}")" || return 2

  if [[ "$priv_plain" != "$base_tree" ]]; then
    _pp_err "drift: private main changed non-overlay paths since the last sync (${base:0:12}); refusing to overwrite them. Changed:"
    git diff-tree -r --no-renames --name-only "$base_tree" "$priv_plain" >&2 || true
    _pp_err "Port the change to the public repo as a PR, or revert it on private main, then sync again. Nothing was changed."
    return 3
  fi

  # Already contains the public tip: nothing to record.
  if git merge-base --is-ancestor "$pub_sha" "$priv_sha" 2>/dev/null; then
    echo "plane-parity: private main already contains ${pub_sha:0:12}; nothing to sync."
    pp_check
    return $?
  fi

  local new_tree commit
  new_tree="$({ _pp_ls "$pub_sha" | _pp_filter plain; _pp_ls "$priv_sha" | _pp_filter overlay; } | _pp_tree_of_records)" \
    || { _pp_err "could not build the sync tree"; return 2; }
  new_tree="$(_pp_sync_hook "$new_tree")" || return 5
  commit="$(printf 'Sync private main with %s (%s)\n' "${_PP_PUB#refs/remotes/}" "${pub_sha:0:12}" \
    | git commit-tree "$new_tree" -p "$priv_sha" -p "$pub_sha")" \
    || { _pp_err "could not create the sync commit (is user.name/user.email set?)"; return 2; }

  # Asked again right before the push: the sync hook ran in between.
  _pp_refuse_same_repo || return 2
  local push_rc=0
  _pp_net push --quiet "$PP_PRIVATE_REMOTE" "$commit:refs/heads/$PP_PRIVATE_BRANCH" 2>/dev/null || push_rc=$?
  if [[ "$push_rc" -eq 124 ]]; then
    _pp_err "push to $PP_PRIVATE_REMOTE took too long; run sync again."
    return 2
  fi
  [[ "$push_rc" -eq 0 ]] || return 4
  echo "plane-parity: pushed sync commit ${commit:0:12} to $PP_PRIVATE_REMOTE/$PP_PRIVATE_BRANCH."
  # For the caller that has to know whether, and from where to where, it moved.
  [[ -z "${PP_SYNC_RESULT_FILE:-}" ]] || printf '%s %s\n' "$priv_sha" "$commit" >"$PP_SYNC_RESULT_FILE" || true
  _pp_fetch "$PP_PRIVATE_REMOTE" || { _pp_err "re-fetch after push failed"; return 2; }
  pp_check
}

pp_sync() {
  local rc=0
  _pp_sync_once || rc=$?
  if [[ "$rc" -eq 4 ]]; then
    _pp_err "push to $PP_PRIVATE_REMOTE/$PP_PRIVATE_BRANCH was rejected; refetching and retrying once."
    rc=0
    _pp_sync_once || rc=$?
    if [[ "$rc" -eq 4 ]]; then
      _pp_err "push rejected again — giving up. Someone else is moving private main; run sync again."
    fi
  fi
  return "$rc"
}

# pp_push_host <remote> — for code-plane-pr.sh: in a project that mirrors, every
# address of the remote is on the configured host. Nothing to do otherwise.
pp_push_host() {
  local rc=0 urls url code
  pp_push_mirror || rc=$?
  [[ "$rc" -eq 1 ]] && return 0
  [[ "$rc" -eq 0 ]] || return 2
  # The project's own code_repo: no other config file can name another target.
  code="$(_repo_config_field code_repo | tr '[:upper:]' '[:lower:]')"
  code="${code//[[:space:]]/}"
  if [[ -z "$code" ]]; then
    _pp_err "this project says plane_mirror but its config.json names no code_repo — refusing."
    return 2
  fi
  local discussion
  discussion="$(_pp_slug_of_config discussion_repo repo)"
  if [[ -z "$discussion" || "$discussion" == "$code" ]]; then
    _pp_err "config.json (or project.json) must name the private repository (discussion_repo or repo), and it must not be code_repo — refusing to push."
    return 2
  fi
  urls="$(git remote get-url --push --all "$1" && git remote get-url "$1")" || return 2
  while IFS= read -r url; do
    if ! [[ "${url,,}" =~ [:/]"$code"(\.git)?/?$ ]]; then
      _pp_err "an address of remote '$1' is not the project's code_repo ($code) — refusing."
      return 2
    fi
    _pp_on_host "$1" "$url" || return 2
  done <<<"$urls"
}

pp_main() {
  if [[ "${1:-}" == "push-host" ]]; then pp_push_host "${2:?remote}"; return; fi
  PP_PRIVATE_REMOTE="${PP_PRIVATE_REMOTE:-origin}"
  PP_PRIVATE_BRANCH="${PP_PRIVATE_BRANCH:-main}"
  PP_PUBLIC_REMOTE="${PP_PUBLIC_REMOTE:-code-plane}"
  PP_PUBLIC_BRANCH="${PP_PUBLIC_BRANCH:-main}"
  PP_OVERLAY_FILE="${PP_OVERLAY_FILE:-}"
  local mode="${1:-}"
  [[ $# -gt 0 ]] && shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --private-remote) PP_PRIVATE_REMOTE="${2:?}"; shift 2 ;;
      --private-branch) PP_PRIVATE_BRANCH="${2:?}"; shift 2 ;;
      --public-remote)  PP_PUBLIC_REMOTE="${2:?}";  shift 2 ;;
      --public-branch)  PP_PUBLIC_BRANCH="${2:?}";  shift 2 ;;
      --overlay-file)   PP_OVERLAY_FILE="${2:?}";   shift 2 ;;
      *) _pp_err "unknown argument: $1"; return 2 ;;
    esac
  done
  if [[ "$mode" != "check" && "$mode" != "sync" ]]; then
    echo "usage: plane-parity.sh check|sync [--private-remote R] [--private-branch B] [--public-remote R] [--public-branch B] [--overlay-file F]" >&2
    return 2
  fi
  if ! pp_mirror_on; then
    _pp_err "plane mirroring is off (config.json needs \"plane_mirror\": true and \"code_repo\")."
    return 2
  fi
  "pp_$mode"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  rc=0
  pp_main "$@" || rc=$?
  exit "$rc"
fi
