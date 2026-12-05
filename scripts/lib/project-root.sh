#!/usr/bin/env bash
# scripts/lib/project-root.sh -- source me. Call-time project-side roots for
# shell scripts. Shell twin of backend/project_paths.py; the two must agree
# (tests/test_project_root_sh.sh holds both against one case table).
#
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/project-root.sh" || exit 1
#   PROJECT_ROOT="$(fx_project_root)" || exit 1      # project data
#   TRUSTED="$(fx_trusted_main_root)"                # authorisation inputs
#
# Three classes of path, three answers:
#   engine code   $FX_ENGINE_DIR (from fx-paths.sh): where this library lives.
#                 Keep using the script's own directory for scripts/, backend/.
#   project data  fx_project_root: .autonomous-team/, .claude/, state files.
#                   layout 2  the project root fx-paths resolved (a broken
#                             project is an error here, not at source time);
#                   layout 1  that root, else the engine dir (in layout 1 the
#                             engine checkout is the project).
#   trust root    fx_trusted_main_root: the main checkout that authorisation
#                 inputs (maintainer allowlist, operate switch) are read from.
#                 Reads no environment variable and not the cwd:
#                 AUTONOMOUS_TEAM_REPO_ROOT, FX_PROJECT_ROOT, FX_LAYOUT,
#                 FX_ENGINE_DIR, GIT_DIR and GIT_WORK_TREE cannot move it.
#
# Sourcing resolves nothing about the project (fx-paths records problems
# instead of failing); fx_project_root is where a project problem surfaces.

_FX_PROJECT_ROOT_LIB_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" 2>/dev/null && pwd -P)"
# The engine tree this library is installed in, never read from the environment.
_FX_PROJECT_ROOT_LIB_ENGINE="$(readlink -f "$_FX_PROJECT_ROOT_LIB_DIR/../..")"

# shellcheck source=scripts/lib/fx-paths.sh
source "$_FX_PROJECT_ROOT_LIB_DIR/fx-paths.sh" || { return 1 2>/dev/null || exit 1; }

fx_project_root() {
  if [ "${FX_LAYOUT:-}" = 2 ] || [ -n "${FX_PATHS_PROJECT_ERROR:-}" ]; then
    fx_require_project_root || return 1
    printf '%s\n' "$FX_PROJECT_ROOT"
  elif [ -n "${FX_PROJECT_ROOT:-}" ]; then
    printf '%s\n' "$FX_PROJECT_ROOT"
  else
    printf '%s\n' "$FX_ENGINE_DIR"
  fi
}

# Main checkout of the git work tree holding $1: the parent of the shared git
# dir (a bare repo or --separate-git-dir answers $1 itself). Env-immune.
_fx_main_checkout_of() {
  local root="$1" common
  common="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common=""
  if [ -z "$common" ]; then
    common="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$root" rev-parse --git-common-dir 2>/dev/null)" || common=""
    case "$common" in "") ;; /*) ;; *) common="$root/$common" ;; esac
  fi
  if [ -z "$common" ] || [ "$(basename "$common")" != ".git" ]; then
    printf '%s\n' "$root"
    return 0
  fi
  (cd "$common/.." 2>/dev/null && pwd -P) || printf '%s\n' "$root"
}

fx_trusted_main_root() {
  local engine="$_FX_PROJECT_ROOT_LIB_ENGINE" top
  if [ "$(basename "$engine")" = engine ] && [ "$(basename "$(dirname "$engine")")" = .fulcrumaxe ]; then
    _fx_main_checkout_of "$(dirname "$(dirname "$engine")")"
    return
  fi
  top="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$engine" rev-parse --show-toplevel 2>/dev/null)" || top=""
  [ -n "$top" ] || top="$engine"
  _fx_main_checkout_of "$(readlink -f "$top")"
}
