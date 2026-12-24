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
# ts-backend/src/git/own-folder.ts is the same thing for the TypeScript side.

# own_folder_default_branch <root>: the remote's default branch, else "main".
own_folder_default_branch() {
  local ref
  ref=$(git -C "$1" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null) || ref=""
  ref="${ref#origin/}"
  printf '%s\n' "${ref:-main}"
}

# own_folder_on_default <root>: 0 when the folder is on the default branch.
# Otherwise 1, with one line on stdout saying where it is and what to do.
own_folder_on_default() {
  local want have where
  want=$(own_folder_default_branch "$1")
  have=$(git -C "$1" branch --show-current 2>/dev/null) || have=""
  [[ "$have" == "$want" ]] && return 0
  if [[ -n "$have" ]]; then where="branch '$have'"; else where="a detached HEAD"; fi
  printf "the project folder is on %s, not '%s'. Nothing was changed. To bring '%s' up to date, save your work and run: git switch %s && git pull --ff-only\n" \
    "$where" "$want" "$want" "$want"
  return 1
}

# own_folder_fast_forward <root>: fetch the default branch and fast-forward to it.
# Call own_folder_on_default first. Returns git's status and passes its output
# through. --no-overwrite-ignore: without it a merge silently replaces an ignored
# file. --no-autostash: a person's merge.autostash must not stash for us.
own_folder_fast_forward() {
  local want
  want=$(own_folder_default_branch "$1")
  LC_ALL=C git -C "$1" fetch origin "$want" 2>&1 || return $?
  LC_ALL=C git -C "$1" merge --ff-only --no-overwrite-ignore --no-autostash "origin/$want" 2>&1
}
