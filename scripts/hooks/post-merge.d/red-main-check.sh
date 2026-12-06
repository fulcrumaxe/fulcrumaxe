#!/usr/bin/env bash
# scripts/hooks/post-merge.d/red-main-check.sh
#
# Post-merge hook step: detect red-main after a PR merges and record
# verdict-overturn(kind=red_main) for each passing role on that PR.
#
# Called by post-merge-hook.sh with:
#   bash scripts/hooks/post-merge.d/red-main-check.sh --pr <N>
#
# Exits 0 unconditionally (non-fatal to the merge pipeline).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
# The merged PR's files and the tests they map to live in the project's main checkout, which is
# only the engine dir in layout 1 from the main checkout.
PROJECT_MAIN="$ENGINE_ROOT"
# shellcheck source=../../lib/project-root.sh
if source "$ENGINE_ROOT/scripts/lib/project-root.sh" 2>/dev/null; then
  PROJECT_MAIN="$(fx_main_root 2>/dev/null)" || PROJECT_MAIN="$ENGINE_ROOT"
fi

PR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --pr) PR="$2"; shift 2 ;;
    *)    shift ;;
  esac
done

if [[ -z "${PR:-}" ]]; then
  echo "[red-main-check] No --pr argument; skipping." >&2
  exit 0
fi

python3 "$ENGINE_ROOT/fx_engine/red_main_check.py" --pr "$PR" --repo-root "$PROJECT_MAIN" || true

exit 0
