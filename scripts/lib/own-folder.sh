#!/usr/bin/env bash
# scripts/lib/own-folder.sh — what the engine may do in the person's own project folder.
#
# That folder may hold work nobody else has a copy of: a branch of their own,
# changed, staged and untracked files, commits not pushed yet. So the only thing
# done here is what git itself refuses when something could be lost: a
# fast-forward of the default branch. Never reset, checkout, switch,
# symbolic-ref, stash, clean, and never moving a file out of the way. When the
# folder is in the way, say what it is and what the person can do.
#
# Every git call goes through _fx_git, so an inherited GIT_DIR or GIT_WORK_TREE
# cannot send it to another repository.
#
# ts-backend/src/git/own-folder.ts is the same thing for the TypeScript side.

if ! declare -F _fx_git >/dev/null; then
  # shellcheck source=scripts/lib/project-root.sh
  source "$(dirname "${BASH_SOURCE[0]}")/project-root.sh" || { return 1 2>/dev/null || exit 1; }
fi

# own_folder_ignored_extras <dir>: `git worktree remove` deletes ignored files
# (.env and the like) without asking. Prints the ignored ones nothing can
# rebuild and returns 1 if there are any, or if git could not say.
own_folder_ignored_extras() {
  local out line name extra found="" lib
  lib="$(dirname "${BASH_SOURCE[0]}")"
  out=$(_fx_git -C "$1" status --porcelain --untracked-files=normal --ignored 2>/dev/null) \
    || { echo "git status failed"; return 1; }
  while IFS= read -r line; do
    [[ "$line" == "!! "* ]] || continue
    name=${line#"!! "}
    name=${name#\"}
    name=${name%\"}
    name=${name%/}
    case "/$name/" in
      */node_modules/*|*/__pycache__/*|*/.pytest_cache/*|*/.ruff_cache/*|*/.mypy_cache/*|*/.cache/*|*/.next/*|*/.turbo/*|*/.venv/*) ;;
      /.github/*)
        # Preflight's copies of the code repository's workflow files are no loss;
        # one that was changed is. A quoted name is not looked into.
        if [[ "$line" != *'"'* ]] && extra=$(python3 -I "$lib/code_copy.py" --unrecorded "$1" "$name" 2>/dev/null); then
          [[ -z "$extra" ]] || found+="${found:+, }${extra//$'\n'/, }"
        else
          found+="${found:+, }$name"
        fi ;;
      *) found+="${found:+, }$name" ;;
    esac
  done <<< "$out"
  [[ -z "$found" ]] || { echo "$found"; return 1; }
}

# own_folder_recorded <root> <tree>: 0 when the registry entries on stdin (JSON)
# name this very folder. The full real path is compared, never the folder's name.
own_folder_recorded() {
  python3 -I -c '
import json, os, sys
root, tree = sys.argv[1], os.path.realpath(sys.argv[2])
for e in json.load(sys.stdin):
    p = e.get("path") if isinstance(e, dict) and e.get("status") != "discarded" else None
    if isinstance(p, str) and p and os.path.realpath(os.path.join(root, p)) == tree:
        sys.exit(0)
sys.exit(1)
' "$1" "$2" 2>/dev/null
}

# own_folder_default_branch <root>: the remote's default branch, else "main".
own_folder_default_branch() {
  local ref
  ref=$(_fx_git -C "$1" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null) || ref=""
  ref="${ref#origin/}"
  printf '%s\n' "${ref:-main}"
}

# own_folder_on_default <root>: 0 when the folder is on the default branch.
# Otherwise 1, with one line on stdout saying where it is and what to do.
own_folder_on_default() {
  local want have where
  want=$(own_folder_default_branch "$1")
  have=$(_fx_git -C "$1" branch --show-current 2>/dev/null) || have=""
  [[ "$have" == "$want" ]] && return 0
  if [[ -n "$have" ]]; then where="branch '$have'"; else where="a detached HEAD"; fi
  printf "the project folder is on %s, not '%s'. Nothing was changed. To bring '%s' up to date, save your work and run: git switch %s && git pull --ff-only\n" \
    "$where" "$want" "$want" "$want"
  return 1
}

# own_folder_fast_forward <root>: fetch the default branch and fast-forward to it.
# Returns git's status and passes its output through. The branch is checked
# again after the fetch, which can take long enough for somebody to switch.
# --no-overwrite-ignore: without it a merge silently replaces an ignored file.
# --no-autostash: a person's merge.autostash must not stash for us.
own_folder_fast_forward() {
  local want
  want=$(own_folder_default_branch "$1")
  LC_ALL=C _fx_git -C "$1" fetch origin "$want" 2>&1 || return $?
  own_folder_on_default "$1" || return 1
  LC_ALL=C _fx_git -C "$1" merge --ff-only --no-overwrite-ignore --no-autostash "origin/$want" 2>&1
}
