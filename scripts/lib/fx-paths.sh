#!/usr/bin/env bash
# scripts/lib/fx-paths.sh -- source me. Exports FX_LAYOUT, FX_PROJECT_ROOT and
# FX_ENGINE_DIR. Shell twin of fx_engine/fx_paths.py; the two must agree.
#
#   source "$(dirname "${BASH_SOURCE[0]}")/fx-paths.sh" || exit 1
#
# Resolution (see fx_engine/fx_paths.py for the full statement):
#   root    $FX_PROJECT_ROOT, else `git rev-parse --show-toplevel` from the
#           current directory. Neither: FX_PROJECT_ROOT is left unset (not an
#           error); a caller that needs the project calls fx_require_project_root.
#           This file's own location is never used to guess the project root.
#   layout  $FX_LAYOUT, else integer key "layout" of
#           <root>/.autonomous-team/engine-install.json (absent = 1); anything
#           other than integer 1 or 2, or bad JSON, is a recorded project-side
#           error. With no root and no $FX_LAYOUT it is left unset.
#   engine  $FX_ENGINE_DIR, else the tree holding this library
#           (FX_PATHS_LIB_DIR/../..), whatever the current directory is. When a
#           root resolves, layout 2 requires <root>/.fulcrumaxe/engine to exist
#           and to be that engine dir; a mismatch is a recorded project-side
#           error.
#
# Source time fails only when FX_ENGINE_DIR is set but not a directory, or the
# library's own tree cannot be resolved. Every project-side problem (bad
# FX_PROJECT_ROOT or FX_LAYOUT, malformed engine-install.json, layout 2 with a
# missing or different engine dir) is recorded in FX_PATHS_PROJECT_ERROR (a
# plain variable, not exported); FX_PROJECT_ROOT and FX_LAYOUT are then left
# unset, and fx_require_project_root prints the error and returns 1. A caller
# that reads the layout must call fx_require_project_root first.
# The engine directory is always symlink-resolved. GIT_DIR and GIT_WORK_TREE are
# honored (git sees them, e.g. under hooks). Sourced under `set -e`, an error
# exits the caller: intended, fail closed; use `source ... || exit 1`.
# Empty variables count as unset. The exports are inherited by child processes,
# so a child resolves to the same answer; sourcing again in the same shell also
# treats them as overrides. Does not change shell options. On failure nothing
# is exported and the caller gets a non-zero status.

# Real location of this file, through symlinks (works from any nested cwd and
# when sourced via a symlink). Reported as FX_PATHS_LIB_DIR for callers that
# want to find sibling libraries; never used to guess the project root.
# shellcheck disable=SC2034
FX_PATHS_LIB_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" 2>/dev/null && pwd -P)"

# Project side: sets root, layout and perr in the caller's (dynamic) scope. A
# problem here is recorded in perr, never fatal: engine-only scripts must keep
# working from a cwd whose project is broken.
_fx_paths_project() {
  local f
  if [ -n "${FX_PROJECT_ROOT:-}" ]; then
    if [ ! -d "$FX_PROJECT_ROOT" ]; then
      perr="fx-paths: FX_PROJECT_ROOT is not a directory: $FX_PROJECT_ROOT"
      return 0
    fi
    root="$(readlink -f "$FX_PROJECT_ROOT")"
  else
    root="$(git rev-parse --show-toplevel 2>/dev/null)" || root=""
    [ -z "$root" ] || root="$(readlink -f "$root")"
  fi

  if [ -n "${FX_LAYOUT:-}" ]; then
    case "$FX_LAYOUT" in
      1|2) layout="$FX_LAYOUT" ;;
      *) perr="fx-paths: FX_LAYOUT must be 1 or 2, got '$FX_LAYOUT'"; return 0 ;;
    esac
  elif [ -n "$root" ]; then
    f="$root/.autonomous-team/engine-install.json"
    if [ ! -e "$f" ]; then
      layout=1
    else
      # Same strict rule as the Python half: a JSON object whose "layout", if
      # present, is the integer 1 or 2 (not a bool, string or float).
      layout="$(python3 -I -c '
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        d = json.load(fh)
except (OSError, ValueError) as e:
    sys.exit("cannot parse %s: %s" % (sys.argv[1], e))
if not isinstance(d, dict):
    sys.exit("%s is not a JSON object" % sys.argv[1])
v = d["layout"] if "layout" in d else 1
if type(v) is not int or v not in (1, 2):
    sys.exit("layout must be 1 or 2, got %r in %s" % (v, sys.argv[1]))
print(v)
' "$f" 2>/dev/null)" || { perr="fx-paths: bad $f"; layout=""; return 0; }
    fi
  fi

  if [ "$layout" = 2 ] && [ -n "$root" ]; then
    f="$(readlink -f "$root/.fulcrumaxe/engine")"
    if [ ! -d "$f" ]; then
      perr="fx-paths: layout 2 but the engine directory is missing: $f"
    elif [ "$engine" != "$f" ]; then
      perr="fx-paths: layout 2 but the engine directory is $engine, not $f"
    fi
  fi
  return 0
}

_fx_paths_resolve() {
  local root="" layout="" engine perr=""
  # Fatal: the engine itself cannot be located.
  if [ -n "${FX_ENGINE_DIR:-}" ]; then
    if [ ! -d "$FX_ENGINE_DIR" ]; then
      echo "fx-paths: FX_ENGINE_DIR is not a directory: $FX_ENGINE_DIR" >&2
      return 1
    fi
    engine="$(readlink -f "$FX_ENGINE_DIR")"
  else
    engine="$(readlink -f "$FX_PATHS_LIB_DIR/../..")"
    if [ -z "$engine" ] || [ ! -d "$engine" ]; then
      echo "fx-paths: cannot resolve the engine directory from $FX_PATHS_LIB_DIR" >&2
      return 1
    fi
  fi

  _fx_paths_project
  if [ -n "$perr" ]; then root=""; layout=""; fi

  # FX_LAYOUT and FX_PROJECT_ROOT are left unset when the project is unresolved
  # or broken; fx_require_project_root then reports why.
  FX_PATHS_PROJECT_ERROR="$perr"
  if [ -n "$layout" ]; then FX_LAYOUT="$layout"; export FX_LAYOUT; else unset FX_LAYOUT; fi
  if [ -n "$root" ]; then FX_PROJECT_ROOT="$root"; export FX_PROJECT_ROOT; else unset FX_PROJECT_ROOT; fi
  FX_ENGINE_DIR="$engine"; export FX_ENGINE_DIR
}

# For callers that need the project or the layout (git, CLAUDE.md, the project
# state dir): fails loudly with the recorded project-side problem, if any.
fx_require_project_root() {
  if [ -n "${FX_PATHS_PROJECT_ERROR:-}" ]; then
    echo "$FX_PATHS_PROJECT_ERROR" >&2
    return 1
  fi
  if [ -z "${FX_PROJECT_ROOT:-}" ]; then
    echo "fx-paths: not inside a git repository and FX_PROJECT_ROOT is not set" >&2
    return 1
  fi
}

_fx_paths_resolve
_fx_paths_rc=$?
unset -f _fx_paths_resolve _fx_paths_project
if [ "$_fx_paths_rc" -ne 0 ]; then
  unset _fx_paths_rc
  return 1 2>/dev/null || exit 1
fi
unset _fx_paths_rc
