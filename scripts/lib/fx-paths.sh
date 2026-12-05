#!/usr/bin/env bash
# scripts/lib/fx-paths.sh -- source me. Exports FX_LAYOUT, FX_PROJECT_ROOT and
# FX_ENGINE_DIR. Shell twin of backend/fx_paths.py; the two must agree.
#
#   source "$(dirname "${BASH_SOURCE[0]}")/fx-paths.sh" || exit 1
#
# Resolution (see backend/fx_paths.py for the full statement):
#   root    $FX_PROJECT_ROOT, else `git rev-parse --show-toplevel` from the
#           current directory. Neither: FX_PROJECT_ROOT is left unset (not an
#           error); a caller that needs the project calls fx_require_project_root.
#           This file's own location is never used to guess the project root.
#   layout  $FX_LAYOUT, else integer key "layout" of
#           <root>/.autonomous-team/engine-install.json (absent = 1); anything
#           other than integer 1 or 2, or bad JSON, is an error. With no root
#           and no $FX_LAYOUT it is left unset.
#   engine  $FX_ENGINE_DIR, else the tree holding this library
#           (FX_PATHS_LIB_DIR/../..), whatever the current directory is. When a
#           root resolves, layout 2 requires <root>/.fulcrumaxe/engine to exist
#           and to be that engine dir; a mismatch is an error.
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

_fx_paths_resolve() {
  local root layout engine f expected
  root=""
  if [ -n "${FX_PROJECT_ROOT:-}" ]; then
    if [ ! -d "$FX_PROJECT_ROOT" ]; then
      echo "fx-paths: FX_PROJECT_ROOT is not a directory: $FX_PROJECT_ROOT" >&2
      return 1
    fi
    root="$(readlink -f "$FX_PROJECT_ROOT")"
  else
    root="$(git rev-parse --show-toplevel 2>/dev/null)" || root=""
    [ -z "$root" ] || root="$(readlink -f "$root")"
  fi

  layout=""
  if [ -n "${FX_LAYOUT:-}" ]; then
    case "$FX_LAYOUT" in
      1|2) layout="$FX_LAYOUT" ;;
      *) echo "fx-paths: FX_LAYOUT must be 1 or 2, got '$FX_LAYOUT'" >&2; return 1 ;;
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
' "$f")" || { echo "fx-paths: bad $f" >&2; return 1; }
    fi
  fi

  # The engine is the tree holding this library, wherever the shell is.
  if [ -n "${FX_ENGINE_DIR:-}" ]; then
    engine="$(readlink -f "$FX_ENGINE_DIR")"
  else
    engine="$(readlink -f "$FX_PATHS_LIB_DIR/../..")"
  fi
  if [ "$layout" = 2 ] && [ -n "$root" ]; then
    expected="$(readlink -f "$root/.fulcrumaxe/engine")"
    if [ ! -d "$expected" ]; then
      echo "fx-paths: layout 2 but the engine directory is missing: $expected" >&2
      return 1
    fi
    if [ "$engine" != "$expected" ]; then
      echo "fx-paths: layout 2 but the engine directory is $engine, not $expected" >&2
      return 1
    fi
  fi

  if [ -n "$layout" ]; then FX_LAYOUT="$layout"; export FX_LAYOUT; else unset FX_LAYOUT; fi
  if [ -n "$root" ]; then FX_PROJECT_ROOT="$root"; export FX_PROJECT_ROOT; else unset FX_PROJECT_ROOT; fi
  FX_ENGINE_DIR="$engine"; export FX_ENGINE_DIR
}

# For callers that need the project (git, CLAUDE.md, the project state dir).
fx_require_project_root() {
  if [ -z "${FX_PROJECT_ROOT:-}" ]; then
    echo "fx-paths: not inside a git repository and FX_PROJECT_ROOT is not set" >&2
    return 1
  fi
}

_fx_paths_resolve
_fx_paths_rc=$?
unset -f _fx_paths_resolve
if [ "$_fx_paths_rc" -ne 0 ]; then
  unset _fx_paths_rc
  return 1 2>/dev/null || exit 1
fi
unset _fx_paths_rc
