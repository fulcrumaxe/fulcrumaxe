#!/usr/bin/env bash
# scripts/lib/plane-build.sh — what code-plane-pr.sh build and scan ask in a
# project that mirrors (plane_mirror). In any other project nothing is done.
#
#   plane-build.sh fresh <sha> <default-branch>
#       <sha> is the tip of the public default branch, fetched now.
#   plane-build.sh guard <target-sha> <branch> <default-branch>
#       [--allow-revert <path>]... -- <repo-path>=<local-file>...
#       fresh, then: a rebuild of an existing branch must not drop lines the
#       base gained since the branch's last commit was built. A deletion is
#       given as <repo-path>=/dev/null.
#
# Exit 0 fine, 1 refused, 5 refused (project), 7 the remote cannot be asked,
# 8 stale rebuild.

_PB_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/plane-parity.sh
source "$_PB_LIB_DIR/plane-parity.sh"

_pb_err() { echo "plane-build: $1" >&2; }

# The remote whose every address is the project's code repository.
_pb_remote() {
  local remote why=""
  for remote in ${CODE_PLANE_REMOTE_OVERRIDE:-$(git remote)}; do
    if why="$(pp_push_host "$remote" 2>&1)"; then
      printf '%s\n' "$remote"
      return 0
    fi
  done
  [[ -z "$why" ]] || printf '%s\n' "$why" >&2
  _pb_err "no git remote is the project's code_repo on its host — refusing"
  return 5
}

# _pb_fresh <remote> <sha> <default-branch>
_pb_fresh() {
  local remote="$1" sha="$2" branch="$3" tip
  if ! _pp_net fetch --quiet --no-tags "$remote" "+refs/heads/${branch}:refs/remotes/${remote}/${branch}" 2>/dev/null; then
    _pb_err "could not fetch $branch from the code repository — refusing to build or scan against a base that may be stale"
    return 7
  fi
  tip="$(git rev-parse -q --verify "refs/remotes/${remote}/${branch}^{commit}")" || return 7
  if [[ "$sha" != "$tip" ]]; then
    _pb_err "${sha:0:12} is not the current tip of the code repository's $branch (${tip:0:12}) — extract and build from the fresh tip"
    return 1
  fi
}

# The last commit published on <branch>, fetched; nothing if there is none.
_pb_prev_commit() {
  local remote="$1" branch="$2" rc=0
  _pp_net ls-remote --exit-code --heads "$remote" "refs/heads/$branch" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -ne 2 ]] || return 0
  if [[ "$rc" -ne 0 ]]; then
    _pb_err "could not check whether '$branch' already exists on the code repository — refusing"
    return 7
  fi
  if ! _pp_net fetch --quiet --no-tags "$remote" "+refs/heads/${branch}:refs/remotes/${remote}/${branch}" 2>/dev/null; then
    _pb_err "could not fetch the existing branch '$branch' from the code repository — refusing"
    return 7
  fi
  git rev-parse -q --verify "refs/remotes/${remote}/${branch}^{commit}" || return 7
}

# _pb_stale_lines <old-base> <target> <path> <new-file> <prev-head> — prints
# "<gained> <missing>": how many non-blank lines the target gained over
# <old-base> in <path>, and how many of those <new-file> lacks (a line counts as
# often as it occurs). A gained line with no exact match still counts as kept
# when the branch and the base changed the SAME old line and the new file holds
# the merge of the two: it keeps every word of the base's line in order, and
# what it has beyond that is exactly what the branch had added. Each such credit
# is printed on stderr as "kept-merged: ..."; a plain miss prints no content.
_pb_stale_lines() {
  local oldb="$1" tgt="$2" path="$3" new="$4" prev="$5" dir rc=0
  local -a diff=(-c core.quotepath=off diff-tree -r -p -U0 --no-renames --no-color --no-ext-diff --no-textconv --no-relative)
  dir="$(mktemp -d)" || return 1
  git "${diff[@]}" "$oldb" "$tgt" -- ":(top,literal)$path" >"$dir/main.diff" || rc=1
  git "${diff[@]}" "$oldb" "$prev" -- ":(top,literal)$path" >"$dir/pr.diff" || rc=1
  [[ "$rc" -ne 0 ]] || python3 -I - "$dir/main.diff" "$dir/pr.diff" "$new" "$path" <<'PY' || rc=1
import re, sys
from collections import Counter
from functools import lru_cache

def raw(p):
    try:
        with open(p, "rb") as f:
            return f.read().decode("utf-8", "surrogateescape")
    except OSError:
        return ""

def hunks(diff):
    hs, cur = [], None
    for l in diff.split("\n"):
        if l.startswith("@@"):
            cur = ([], [])
            hs.append(cur)
        elif cur is not None and l.startswith("-"):
            cur[0].append(l[1:])
        elif cur is not None and l.startswith("+"):
            cur[1].append(l[1:])
    return hs

TOK = re.compile(r"\w+|[^\w\s]")
@lru_cache(maxsize=None)
def toks(s): return tuple(TOK.findall(s))
@lru_cache(maxsize=None)
def bag(s): return Counter(toks(s))
@lru_cache(maxsize=None)
def words(s): return frozenset(toks(s))

def subseq(small, big):
    it = iter(big)
    return all(c in it for c in small)

def clip(t):
    t = re.sub("[\x00-\x1f\x7f-\x9f]", "?", t)
    return t[:200]

main_h = hunks(raw(sys.argv[1]))
pr_h = hunks(raw(sys.argv[2]))
rebuilt = [l for l in raw(sys.argv[3]).split("\n") if l.strip()]
path = sys.argv[4]

gained = [(m, rem) for rem, add in main_h for m in add if m.strip()]
have = Counter(rebuilt)
left = []
for m, rem in gained:
    if have[m] > 0:
        have[m] -= 1
    else:
        left.append((m, rem))

def merged_line(m, rem):
    # Only a line that keeps every word of m in order can be it.
    cands = [r for r, n in have.items() if n > 0 and r != m and words(m) <= words(r) and subseq(toks(m), toks(r))]
    for b in rem if cands else []:
        for prem, padd in pr_h:
            if b not in prem:
                continue
            for p in padd:
                allowed = bag(p) - bag(b)
                for r in cands:
                    extra = bag(r) - bag(m)
                    need = allowed - bag(m)
                    if extra and not (extra - allowed) and not (need - extra):
                        return r
    return None

missing = 0
for m, rem in left:
    hit = merged_line(m, rem)
    if hit is None:
        missing += 1
    else:
        have[hit] -= 1
        sys.stderr.write("kept-merged: %s: %s => %s\n" % (clip(path), clip(m), clip(hit)))
print("%d %d" % (len(gained), missing))
PY
  rm -rf "$dir"
  [[ "$rc" -eq 0 ]] || _pb_err "stale check: the lines of $path could not be compared — refusing"
  return "$rc"
}

_pb_guard() {
  local target="$1" branch="$2" default="$3" remote prev prev_parent path file
  local old_blob new_blob counts gained missing ar allowed stale=0
  shift 3
  local -a allow=()
  while [[ "${1:-}" == --allow-revert ]]; do
    allow+=("$2")
    shift 2
  done
  [[ "${1:-}" == -- ]] && shift
  for file in "$@"; do
    path="${file%%=*}"
    if [[ "$path" == *[[:cntrl:]]* || "$path" == *'"'* || "$path" == *'\'* ]]; then
      _pb_err "a path with a quote, backslash or control character cannot be scanned reliably — refusing: $(printf '%q' "$path")"
      return 5
    fi
  done
  remote="$(_pb_remote)" || return $?
  _pb_fresh "$remote" "$target" "$default" || return $?
  prev="$(_pb_prev_commit "$remote" "$branch")" || return $?
  [[ -n "$prev" ]] || return 0
  prev_parent="$(git rev-parse -q --verify "${prev}^1^{commit}")" || return 0
  [[ "$prev_parent" != "$target" ]] || return 0
  for file in "$@"; do
    path="${file%%=*}"
    file="${file#*=}"
    old_blob="$(git rev-parse -q --verify "${prev_parent}:${path}" || true)"
    new_blob="$(git rev-parse -q --verify "${target}:${path}" || true)"
    [[ -n "$new_blob" && "$old_blob" != "$new_blob" ]] || continue
    counts="$(_pb_stale_lines "$prev_parent" "$target" "$path" "$file" "$prev")" || return 1
    read -r gained missing <<<"$counts"
    [[ "${missing:-0}" -gt 0 ]] || continue
    allowed=0
    for ar in ${allow[@]+"${allow[@]}"}; do [[ "$ar" == "$path" ]] && allowed=1; done
    if [[ "$allowed" -eq 1 ]]; then
      _pb_err "--allow-revert: $path drops $missing of $gained line(s) the base gained since the previous commit of '$branch' (accepted on request)"
    else
      _pb_err "stale rebuild: $path is missing $missing of $gained line(s) the base gained since the previous commit of '$branch' (${prev_parent:0:12}); rebuild from the base's current file with a three-way merge, or pass --allow-revert $path if the revert is intended"
      stale=8
    fi
  done
  return "$stale"
}

pb_main() {
  local mode="${1:-}" mirror=0 remote
  [[ $# -gt 0 ]] && shift
  pp_push_mirror || mirror=$?
  [[ "$mirror" -ne 2 ]] || return 5
  [[ "$mirror" -eq 0 ]] || return 0
  case "$mode" in
    fresh)
      remote="$(_pb_remote)" || return $?
      _pb_fresh "$remote" "$(git rev-parse -q --verify "${1:?sha}^{commit}")" "${2:?branch}"
      ;;
    guard) _pb_guard "$@" ;;
    *) echo "usage: plane-build.sh fresh <sha> <branch> | guard <target> <branch> <default> [--allow-revert p]... -- p=file..." >&2
       return 5 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -uo pipefail
  export GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null
  pb_main "$@"
  exit $?
fi
