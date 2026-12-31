#!/usr/bin/env bash
# scripts/bootstrap-deps.sh — install Node + Python runtime dependencies for
# a freshly coldstarted project.
#
# Usage:
#   Sourced:  source scripts/bootstrap-deps.sh; bootstrap_deps_main
#   Direct:   bash scripts/bootstrap-deps.sh [--dry-run]
#
# Neither scripts/coldstart.sh nor loop-bootstrap/bootstrap.sh ever installs
# actual dependencies — a fresh checkout ends up with none of the runtime
# deps present (D#1637). This module is the single place that does the
# installing; coldstart.sh only sources it and calls it (module-per-feature).
#
# What it does, per component:
#   - dashboard/, ts-backend/, tui/ (presence-based — skip any dir that
#     doesn't exist or has no package.json): `bun install` for ts-backend/
#     when bun.lock is present, else `npm ci` when package-lock.json is
#     present, else `npm install`.
#   - Python backend: create (or reuse) .venv/ at the repo root and
#     `pip install -r requirements.txt`, using the root requirements.txt
#     and falling back to fx_engine/requirements.txt if the root file is
#     absent.
#
# Idempotent: a component whose node_modules/.bin already has real binaries
# in it, or a .venv/ whose install ended well, is reported as a fast skip
# rather than reinstalled from scratch.
#
# --dry-run prints the same per-component plan and exits 0 WITHOUT running
# any install command or creating a venv.
#
# Plain-English `[bootstrap-deps] ...` messages only — no Python traceback,
# no bash stack trace, matching scripts/lib/coldstart-preflight.sh convention.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

NODE_COMPONENTS=(dashboard ts-backend tui)

# ---------------------------------------------------------------------------
# Node components
# ---------------------------------------------------------------------------

_bootstrap_deps_node_cmd() {
  local dir="$1"
  if [[ "$dir" == "ts-backend" && -f "$REPO_ROOT/$dir/bun.lock" ]]; then
    echo "bun install"
  elif [[ -f "$REPO_ROOT/$dir/package-lock.json" ]]; then
    echo "npm ci"
  else
    echo "npm install"
  fi
}

_bootstrap_deps_node_populated() {
  local bindir="$REPO_ROOT/$1/node_modules/.bin"
  [[ -d "$bindir" ]] && [[ -n "$(ls -A "$bindir" 2>/dev/null)" ]]
}

bootstrap_deps_node() {
  local dir="$1"
  local dry_run="$2"
  local path="$REPO_ROOT/$dir"

  if [[ ! -f "$path/package.json" ]]; then
    return 0
  fi

  # ts-backend/ is the additive TypeScript port; nothing the installed engine
  # runs needs it (the dashboard defaults to the Python backend, and preflight
  # skips its gate when the folder is absent). Without bun it is skipped, not
  # failed - in dry-run too, so the plan matches what a real run does.
  if [[ "$dir" == "ts-backend" ]] && ! command -v bun >/dev/null 2>&1; then
    echo "[bootstrap-deps] ts-backend/: skipped (TypeScript backend; bun not installed)"
    return 0
  fi

  local cmd
  cmd="$(_bootstrap_deps_node_cmd "$dir")"

  if _bootstrap_deps_node_populated "$dir"; then
    echo "[bootstrap-deps] $dir/: node_modules/.bin already populated — skip"
    return 0
  fi

  if [[ "$dry_run" -eq 1 ]]; then
    echo "[bootstrap-deps] $dir/: would run '$cmd' (dry-run, no mutation)"
    return 0
  fi

  echo "[bootstrap-deps] $dir/: running '$cmd'..."
  if ! (cd "$path" && $cmd); then
    echo "[bootstrap-deps] ERROR: '$cmd' failed in $dir/ — fix the error above and re-run." >&2
    return 1
  fi
  echo "[bootstrap-deps] $dir/: done"
}

# ---------------------------------------------------------------------------
# Python backend
# ---------------------------------------------------------------------------

bootstrap_deps_python() {
  local dry_run="$1"
  local venv="$REPO_ROOT/.venv"
  local req="$REPO_ROOT/requirements.txt"

  if [[ ! -f "$req" ]]; then
    req="$REPO_ROOT/fx_engine/requirements.txt"
  fi

  if [[ ! -f "$req" ]]; then
    echo "[bootstrap-deps] python: no requirements.txt found at repo root or fx_engine/ — skipping"
    return 0
  fi

  # The installer leaves a user's own requirements.txt alone and writes the
  # engine's list to requirements-fulcrumaxe.txt; install it alongside.
  local sidecar="$REPO_ROOT/requirements-fulcrumaxe.txt"
  local -a req_args=(-r "$req") req_files=("$req")
  if [[ -f "$sidecar" && "$sidecar" != "$req" ]]; then
    req_args+=(-r "$sidecar")
    req_files+=("$sidecar")
  fi

  # A .venv/ alone proves nothing: it is there after a failed install too. Done
  # means the marker written below, holding the checksum of these requirements
  # files. Without it the normal install runs again, which is quick and needs no
  # network when everything is already there. pip cannot be asked instead: its
  # dry run also succeeds when it would install something.
  local marker="$venv/.fx-deps-installed" sum
  sum="$(cat "${req_files[@]}" | cksum)" || return 1
  if [[ -x "$venv/bin/python3" && -f "$marker" && ! -L "$marker" && "$(cat "$marker")" == "$sum" ]]; then
    echo "[bootstrap-deps] python: .venv/ already installed — skip (remove .venv/ first to force a reinstall)"
    return 0
  fi

  if [[ "$dry_run" -eq 1 ]]; then
    echo "[bootstrap-deps] python: would create $venv if needed and run 'pip install -r $req' (dry-run, no mutation)"
    return 0
  fi

  if [[ ! -x "$venv/bin/python3" ]]; then
    echo "[bootstrap-deps] python: creating venv at $venv..."
    if ! python3 -m venv "$venv"; then
      echo "[bootstrap-deps] ERROR: failed to create venv at $venv — is the python3 venv module installed?" >&2
      return 1
    fi
  elif [[ ! -x "$venv/bin/pip" ]]; then
    # A venv whose creation stopped half way, or one made without pip. -I keeps
    # files in this folder from standing in for the module.
    "$venv/bin/python3" -I -m ensurepip --default-pip >/dev/null || {
      echo "[bootstrap-deps] ERROR: $venv has no pip and none could be added — remove .venv/ and re-run." >&2
      return 1
    }
  fi

  echo "[bootstrap-deps] python: installing from $req..."
  rm -f "$marker"
  if ! "$venv/bin/pip" install "${req_args[@]}"; then
    echo "[bootstrap-deps] ERROR: 'pip install -r $req' failed — see output above. .venv/ is left in place; running this again (online) repeats the install." >&2
    return 1
  fi
  # Temporary file and rename: never half written, never through a link.
  local tmp
  tmp="$(mktemp "$venv/.fx-deps.XXXXXX")" && printf '%s\n' "$sum" >"$tmp" && mv -f "$tmp" "$marker" || {
    echo "[bootstrap-deps] ERROR: installed, but $marker could not be written; the next run installs again." >&2
    return 1
  }
  echo "[bootstrap-deps] python: done"
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

bootstrap_deps_main() {
  local dry_run=0
  for arg in "$@"; do
    case "$arg" in
      --dry-run) dry_run=1 ;;
      *)
        echo "[bootstrap-deps] unknown flag: $arg" >&2
        return 1
        ;;
    esac
  done

  local status=0
  local c
  for c in "${NODE_COMPONENTS[@]}"; do
    bootstrap_deps_node "$c" "$dry_run" || status=1
  done
  bootstrap_deps_python "$dry_run" || status=1

  if [[ "$status" -eq 0 ]]; then
    if [[ "$dry_run" -eq 1 ]]; then
      echo "[bootstrap-deps] dry-run complete — nothing was installed."
    else
      echo "[bootstrap-deps] all dependencies present."
    fi
  fi
  return "$status"
}

# Allow direct execution for smoke-testing this module in isolation:
#   bash scripts/bootstrap-deps.sh [--dry-run]
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  set +e
  bootstrap_deps_main "$@"
  exit $?
fi
