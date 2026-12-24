#!/usr/bin/env bash
# scripts/lib/project-root.sh -- source me. Call-time project-side roots for
# shell scripts. Shell twin of fx_engine/project_paths.py; the two must agree
# (tests/test_project_root_sh.sh holds both against one case table).
#
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/project-root.sh" || exit 1
#   PROJECT_ROOT="$(fx_project_root)" || exit 1      # project data
#   SHARED="$(fx_main_root)"                         # state shared by all worktrees
#   TRUSTED="$(fx_trusted_main_root)"                # authorisation inputs
#
# Three classes of path, three answers:
#   engine code   $FX_ENGINE_DIR (from fx-paths.sh): where this library lives.
#                 Keep using the script's own directory for scripts/, fx_engine/.
#   project data  fx_project_root: .autonomous-team/, .claude/, state files.
#                   layout 2  the project root fx-paths resolved (a broken
#                             project is an error here, not at source time);
#                   layout 1  that root, else the engine dir (in layout 1 the
#                             engine checkout is the project).
#   shared state  fx_main_root: the main checkout of the project root. State that
#                 every linked worktree of the project must see as one copy (the
#                 worktree registry, the orphan archive, the worktrees dir)
#                 lives here; a worktree's own toplevel would split it.
#   trust root    fx_trusted_main_root: the main checkout that authorisation
#                 inputs (maintainer allowlist, operate switch) are read from.
#                 Reads no environment variable and not the cwd:
#                 AUTONOMOUS_TEAM_REPO_ROOT, FX_PROJECT_ROOT, FX_LAYOUT,
#                 FX_ENGINE_DIR, GIT_DIR, GIT_WORK_TREE and the other git discovery variables cannot move it.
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

# The object store of that project's git repository (shared by its worktrees).
# Nothing is printed when it is not a repository.
fx_own_git_objects() {
  local common
  common="$(_fx_git -C "$(fx_own_project_root)" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 0
  printf '%s/objects\n' "$common"
}

# The project this engine is installed in, whatever the cwd or the environment
# say: in layout 2 the folder holding .fulcrumaxe/engine, in layout 1 the engine
# tree itself. For scripts that pull, install hooks or write state, where another
# repository's cwd must never redirect them.
fx_own_project_root() {
  local engine="$_FX_PROJECT_ROOT_LIB_ENGINE"
  if [ "$(basename "$engine")" = engine ] && [ "$(basename "$(dirname "$engine")")" = .fulcrumaxe ]; then
    dirname "$(dirname "$engine")"
  else
    printf '%s\n' "$engine"
  fi
}

# True when this engine tree is a project install (layout 2).
fx_engine_installed() {
  [ "$(fx_own_project_root)" != "$_FX_PROJECT_ROOT_LIB_ENGINE" ]
}

# git with every discovery-altering variable removed. Keep in step with
# _GIT_DISCOVERY_VARS in fx_engine/repo_root.py.
_fx_git() {
  local -a unset_args=()
  local v
  for v in GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
      GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_PREFIX GIT_CEILING_DIRECTORIES \
      GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_CONFIG GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM \
      GIT_CONFIG_NOSYSTEM GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_SHALLOW_FILE \
      GIT_GRAFT_FILE GIT_REPLACE_REF_BASE GIT_NO_REPLACE_OBJECTS; do
    unset_args+=(-u "$v")
  done
  while IFS= read -r v; do
    case "$v" in GIT_CONFIG_KEY_*|GIT_CONFIG_VALUE_*) unset_args+=(-u "$v") ;; esac
  done < <(compgen -e)
  env "${unset_args[@]}" git "$@"
}

# Main checkout of the git work tree holding $1: the parent of the shared git
# dir (a bare repo or --separate-git-dir answers $1 itself). Env-immune.
_fx_main_checkout_of() {
  local root="$1" common
  common="$(_fx_git -C "$root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common=""
  if [ -z "$common" ]; then
    common="$(_fx_git -C "$root" rev-parse --git-common-dir 2>/dev/null)" || common=""
    case "$common" in "") ;; /*) ;; *) common="$root/$common" ;; esac
  fi
  if [ -z "$common" ] || [ "$(basename "$common")" != ".git" ]; then
    printf '%s\n' "$root"
    return 0
  fi
  (cd "$common/.." 2>/dev/null && pwd -P) || printf '%s\n' "$root"
}

fx_main_root() {
  local root
  root="$(fx_project_root)" || return 1
  _fx_main_checkout_of "$(readlink -f "$root")"
}

fx_trusted_main_root() {
  local engine="$_FX_PROJECT_ROOT_LIB_ENGINE" top
  if [ "$(basename "$engine")" = engine ] && [ "$(basename "$(dirname "$engine")")" = .fulcrumaxe ]; then
    _fx_main_checkout_of "$(dirname "$(dirname "$engine")")"
    return
  fi
  top="$(_fx_git -C "$engine" rev-parse --show-toplevel 2>/dev/null)" || top=""
  [ -n "$top" ] || top="$engine"
  _fx_main_checkout_of "$(readlink -f "$top")"
}

# True when the project root is the trusted main checkout itself. Gate for
# anything destructive aimed at "the parent checkout" (reset --hard): a cwd
# inside some other git work tree must never be mistaken for the project.
fx_project_is_trusted_main() {
  local root trusted
  root="$(fx_project_root)" || return 1
  trusted="$(fx_trusted_main_root)" || return 1
  [ "$(readlink -f "$root")" = "$(readlink -f "$trusted")" ]
}
