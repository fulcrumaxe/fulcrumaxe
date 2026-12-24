#!/usr/bin/env bash
# fx_process_is_ours PID: true only when the process was started inside this
# project (its working directory is the project or below it). A sweep that
# signals processes by name must ask this first: a second project on the same
# machine runs the same commands. Where /proc cannot say, the answer is no.
# Source scripts/lib/project-root.sh before this file.

#
# A different project kept inside this one (its own engine install, or its own
# git repository that is not a worktree of this one) is not ours either.

_fx_git_common() {
  _fx_git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null
}

fx_process_is_ours() {
  local cwd root dir ours
  cwd="$(readlink "/proc/$1/cwd" 2>/dev/null)" || return 1
  root="$(fx_own_project_root)" || return 1
  root="$(readlink -f "$root")" || return 1
  [ -n "$root" ] && [ "$root" != / ] || return 1
  dir="${cwd% (deleted)}"
  case "$dir" in "$root"|"$root"/*) ;; *) return 1 ;; esac
  ours="$(_fx_git_common "$root")" || ours=""
  while [ "$dir" != "$root" ]; do
    if [ -e "$dir/.git" ]; then
      [ -n "$ours" ] && [ "$(_fx_git_common "$dir")" = "$ours" ]
      return   # a worktree of this project (with its own copy of the install), or another repository
    fi
    if [ -e "$dir/.autonomous-team/engine-install.json" ] || [ -d "$dir/.fulcrumaxe/engine" ]; then
      return 1
    fi
    dir="$(dirname "$dir")"
  done
  return 0
}
