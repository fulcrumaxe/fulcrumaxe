#!/usr/bin/env bash
# fx_process_is_ours PID: true only when the process was started inside this
# project (its working directory is the project or below it). A sweep that
# signals processes by name must ask this first: a second project on the same
# machine runs the same commands. Where /proc cannot say, the answer is no.
# Source scripts/lib/project-root.sh before this file.

fx_process_is_ours() {
  local cwd root
  cwd="$(readlink "/proc/$1/cwd" 2>/dev/null)" || return 1
  root="$(fx_own_project_root)" || return 1
  root="$(readlink -f "$root")" || return 1
  [ -n "$root" ] && [ "$root" != / ] || return 1
  case "${cwd% (deleted)}" in "$root"|"$root"/*) return 0 ;; esac
  return 1
}
