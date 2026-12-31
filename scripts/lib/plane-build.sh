#!/usr/bin/env bash
# scripts/lib/plane-build.sh — what code-plane-pr.sh build and scan ask in a
# project that mirrors (plane_mirror). In any other project nothing is done.
#
#   plane-build.sh fresh <sha> <default-branch>
#       <sha> is the tip of the public default branch, fetched now.
#   plane-build.sh stack-tip <parent-branch> <default-branch>
#       the fetched tip of an open pull request's branch, to stack on; refused
#       in a project that does not mirror.
#   plane-build.sh guard <target-sha> <branch> <default-branch>
#       [--rebasing] [--stack-on <parent-branch>] [--allow-revert <path>]... -- <repo-path>=<local-file>...
#       fresh (or, stacked, <target-sha> is the parent's tip), then: a rebuild
#       of an existing branch must not drop lines the base gained since the
#       branch's last commit was built. A deletion is given as
#       <repo-path>=/dev/null. Stacked, and with --rebasing (the move onto the
#       default branch after the parent was merged), that old base is the parent
#       of the commit this worktree last pushed there (else of the branch's tip).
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
# "<gained> <missing> <removed> <revived>" for <path>, over non-blank lines and
# by how often each occurs in <old-base>, <target>, <prev-head> and <new-file>:
# missing = copies the target gained that <new-file> lacks (allowing for copies
# the branch itself took out), revived = copies the target removed that are in
# <new-file> again (allowing for copies the branch added; a line without a
# letter or digit is not counted here). A gained line with no exact match still
# counts as kept when the branch and the base changed the SAME old line and the
# new file holds the merge of the two: it keeps every word of the base's line in
# order, and what it has beyond that is exactly what the branch had added. Each
# such credit is printed on stderr as "kept-merged: ..."; a plain miss prints no
# content.
_pb_stale_lines() {
  local oldb="$1" tgt="$2" path="$3" new="$4" prev="$5" dir rc=0
  local -a diff=(-c core.quotepath=off diff-tree -r -p -U0 --no-renames --no-color --no-ext-diff --no-textconv --no-relative)
  dir="$(mktemp -d)" || return 1
  git "${diff[@]}" "$oldb" "$tgt" -- ":(top,literal)$path" >"$dir/main.diff" || rc=1
  git "${diff[@]}" "$oldb" "$prev" -- ":(top,literal)$path" >"$dir/pr.diff" || rc=1
  local ref name
  for name in old:"$oldb" tgt:"$tgt" prev:"$prev"; do
    ref="${name#*:}:$path"
    if git rev-parse -q --verify "$ref" >/dev/null; then
      git cat-file blob "$ref" >"$dir/${name%%:*}" || rc=1
    else
      : >"$dir/${name%%:*}"
    fi
  done
  [[ "$rc" -ne 0 ]] || python3 -I - "$dir/main.diff" "$dir/pr.diff" "$new" "$path" "$dir/old" "$dir/tgt" "$dir/prev" <<'PY' || rc=1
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

def count(p):
    return Counter(l for l in raw(p).split("\n") if l.strip())

main_h = hunks(raw(sys.argv[1]))
pr_h = hunks(raw(sys.argv[2]))
path = sys.argv[4]
new, old, tgt, prev = (count(sys.argv[i]) for i in (3, 5, 6, 7))

# Lines of the file that the target does not already account for.
have = Counter({r: new[r] - tgt[r] for r in new if new[r] > tgt[r]})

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

gained = missing = removed = revived = 0
for line in set(old) | set(tgt):
    moved = tgt[line] - old[line]
    own = prev[line] - old[line]
    if moved > 0:
        gained += moved
        short = min(moved, max(0, tgt[line] + min(own, 0) - new[line]))
        for _ in range(short):
            rem = [b for r, add in main_h if line in add for b in r]
            hit = merged_line(line, rem)
            if hit is None:
                missing += 1
            else:
                have[hit] -= 1
                sys.stderr.write("kept-merged: %s: %s => %s\n" % (clip(path), clip(line), clip(hit)))
    elif moved < 0 and re.search(r"\w", line):
        removed += -moved
        revived += min(-moved, max(0, new[line] - tgt[line] - max(own, 0)))
print("%d %d %d %d" % (gained, missing, removed, revived))
PY
  rm -rf "$dir"
  [[ "$rc" -eq 0 ]] || _pb_err "stale check: the lines of $path could not be compared — refusing"
  return "$rc"
}

# The code repository as gh takes it, with the host written out: GH_HOST from
# the environment must not send it somewhere else.
_pb_slug() {
  local code host
  code="$(_repo_config_field code_repo)"
  code="${code//[[:space:]]/}"
  host="$(_pp_slug_of_config plane_mirror_host)"
  case "$host" in
    local) printf '%s\n' "$code" ;;  # path remotes in tests
    "") printf 'github.com/%s\n' "$code" ;;
    *) printf '%s/%s\n' "$host" "$code" ;;
  esac
}

# _pb_stack_tip <remote> <parent-branch> <default-branch> — the fetched tip of a
# stack parent. It has to be the head branch of an open pull request of the code
# repository itself, and the API's head has to be what was fetched: that ties
# the tip to the public repository, not to whatever the remote served.
_pb_stack_tip() {
  local remote="$1" parent="$2" default="$3" tip head
  if ! git check-ref-format "refs/heads/$parent" >/dev/null 2>&1 \
     || [[ "$parent" == -* || "$parent" == "$default" || "$parent" == refs/* ]]; then
    _pb_err "'$parent' is not a branch to stack on — refusing"
    return 5
  fi
  if ! _pp_net fetch --quiet --no-tags "$remote" "+refs/heads/${parent}:refs/remotes/${remote}/${parent}" 2>/dev/null; then
    _pb_err "could not fetch the stack parent '$parent' from the code repository — refusing"
    return 7
  fi
  tip="$(git rev-parse -q --verify "refs/remotes/${remote}/${parent}^{commit}")" || return 7
  if ! head="$(gh pr list --repo "$(_pb_slug)" --head "$parent" --state open --json isCrossRepository,headRefOid \
      --jq '[.[] | select(.isCrossRepository == false)][0].headRefOid // empty' 2>/dev/null)"; then
    _pb_err "could not ask for the pull request of the stack parent '$parent' — refusing"
    return 7
  fi
  if [[ -z "$head" ]]; then
    _pb_err "the stack parent '$parent' is not the head branch of an open pull request of the code repository — refusing"
    return 1
  fi
  if [[ "$head" != "$tip" ]]; then
    _pb_err "the stack parent '$parent': its pull request's head (${head:0:12}) is not the fetched tip (${tip:0:12}) — it moved; try again"
    return 1
  fi
  printf '%s\n' "$tip"
}

_pb_guard() {
  local target="$1" branch="$2" default="$3" remote prev prev_parent path file
  local old_blob new_blob counts gained missing removed revived ar allowed stale=0 parent="" tip
  local rebasing=false own record
  shift 3
  if [[ "${1:-}" == --rebasing ]]; then
    rebasing=true
    shift
  fi
  if [[ "${1:-}" == --stack-on ]]; then
    parent="$2"
    shift 2
  fi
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
  if [[ -n "$parent" ]]; then
    if [[ "$parent" == "$branch" ]]; then
      _pb_err "a branch cannot be stacked on itself"
      return 2
    fi
    tip="$(_pb_stack_tip "$remote" "$parent" "$default")" || return $?
    if [[ "$target" != "$tip" ]]; then
      _pb_err "${target:0:12} is not the current tip of the stack parent '$parent' (${tip:0:12}) — build on its fresh tip"
      return 1
    fi
  else
    _pb_fresh "$remote" "$target" "$default" || return $?
  fi
  prev="$(_pb_prev_commit "$remote" "$branch")" || return $?
  [[ -n "$prev" ]] || return 0
  # Only what the base gained or lost counts. Where the branch already holds all
  # of the base (a commit added to it since), there is nothing to take back.
  prev_parent="$(git merge-base "$prev" "$target")" || { _pb_err "'$branch' and the base share no history — refusing"; return 1; }
  [[ "$prev_parent" != "$target" ]] || { _pb_name_extra "$prev_parent" "$prev" "$branch"; return 0; }
  # Stacked, or moving onto the default branch after the parent was merged, the
  # previous commit sits on the parent's old tip, which the base no longer holds:
  # that tip is the old base. It is the parent of what was built here; a commit
  # somebody added on top is named below instead of being taken for the base.
  if [[ -n "$parent" || "$rebasing" == true ]]; then
    own="$prev"
    record="$(git rev-parse -q --verify "refs/worktree/code-plane-pr/pushed/${branch}^{commit}" || true)"
    if [[ -n "$record" ]] && git merge-base --is-ancestor "$record" "$prev"; then own="$record"; fi
    prev_parent="$(git rev-parse -q --verify "${own}^1^{commit}")" || return 0
  fi
  _pb_name_extra "$prev_parent" "$prev" "$branch"
  for file in "$@"; do
    path="${file%%=*}"
    file="${file#*=}"
    old_blob="$(git rev-parse -q --verify "${prev_parent}:${path}" || true)"
    new_blob="$(git rev-parse -q --verify "${target}:${path}" || true)"
    [[ "$old_blob" != "$new_blob" ]] || continue
    allowed=0
    for ar in ${allow[@]+"${allow[@]}"}; do [[ "$ar" == "$path" ]] && allowed=1; done
    local -a found=()
    if [[ -z "$new_blob" ]]; then
      [[ "$file" != /dev/null ]] || continue
      found+=("$path was deleted on the base since the previous commit of '$branch' and would come back")
    else
      counts="$(_pb_stale_lines "$prev_parent" "$target" "$path" "$file" "$prev")" || return 1
      read -r gained missing removed revived <<<"$counts"
      [[ "${missing:-0}" -eq 0 ]] \
        || found+=("$path is missing $missing of $gained line(s) the base gained since the previous commit of '$branch'")
      [[ "${revived:-0}" -eq 0 ]] \
        || found+=("$path brings back $revived of $removed line(s) the base removed since the previous commit of '$branch'")
    fi
    local what
    for what in ${found[@]+"${found[@]}"}; do
      if [[ "$allowed" -eq 1 ]]; then
        _pb_err "--allow-revert: $what (accepted on request)"
      else
        _pb_err "stale rebuild: $what (${prev_parent:0:12}); rebuild from the base's current file with a three-way merge, or pass --allow-revert $path if the revert is intended"
        stale=8
      fi
    done
  done
  # Without this worktree's record of its push, an added commit cannot be told
  # apart, so say what the branch's newest one is.
  if [[ "$stale" -ne 0 && ( -n "$parent" || "$rebasing" == true ) ]]; then
    _pb_err "the newest commit on '$branch' is $(git log -1 --format='%h by %an: %s' "$prev" | tr -d '[:cntrl:]' | cut -c1-160); if somebody else added it, take it over first"
  fi
  return "$stale"
}

# A published branch holding more than one commit got one from somewhere else
# (the web, another machine): build makes one commit, so say what would go.
_pb_name_extra() {
  local n
  n="$(git rev-list --count "$1..$2")" || return 0
  [[ "$n" -gt 1 ]] || return 0
  _pb_err "WARNING: '$3' on the code repository holds $n commits (newest ${2:0:12}); what is built here is one commit from the files given, so take over what the others changed or push --force drops it"
}

pb_main() {
  local mode="${1:-}" mirror=0 remote
  [[ $# -gt 0 ]] && shift
  pp_push_mirror || mirror=$?
  [[ "$mirror" -ne 2 ]] || return 5
  if [[ "$mirror" -ne 0 ]]; then
    [[ "$mode" == stack-tip ]] || return 0
    _pb_err "--stack-on is for a project that mirrors (plane_mirror) — refusing"
    return 5
  fi
  case "$mode" in
    stack-tip)
      remote="$(_pb_remote)" || return $?
      _pb_stack_tip "$remote" "${1:?parent}" "${2:?default branch}"
      ;;
    fresh)
      remote="$(_pb_remote)" || return $?
      _pb_fresh "$remote" "$(git rev-parse -q --verify "${1:?sha}^{commit}")" "${2:?branch}"
      ;;
    guard) _pb_guard "$@" ;;
    *) echo "usage: plane-build.sh fresh <sha> <branch> | stack-tip <parent> <default> | guard <target> <branch> <default> [--stack-on b] [--allow-revert p]... -- p=file..." >&2
       return 5 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -uo pipefail
  export GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null
  pb_main "$@"
  exit $?
fi
