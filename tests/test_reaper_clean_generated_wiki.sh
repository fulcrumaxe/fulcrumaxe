#!/usr/bin/env bash
# test_reaper_clean_generated_wiki.sh — the --clean-generated-wiki flag.
#
# It used to check out two generated wiki reports in an unrecorded folder and
# then remove the folder. Unrecorded folders are not removed any more, so the
# flag is still accepted (callers pass it) and changes nothing.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT_REAL="$(cd "$SCRIPT_DIR/.." && pwd)"
REGISTRY_LIB="${REPO_ROOT_REAL}/scripts/lib/worktree-registry.sh"

TMPDIR_ROOT=$(mktemp -d)
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
REPO="${TMPDIR_ROOT}/repo"
git init --quiet -b main "$REPO"
git -C "$REPO" config user.email "test@test.com"
git -C "$REPO" config user.name "Test"
git -C "$REPO" commit --quiet --allow-empty -m init
ORPHAN="$REPO/.claude/worktrees/wiki-only"
mkdir -p "$REPO/.autonomous-team" "$ORPHAN"
printf '[]\n' > "$REPO/.autonomous-team/worktrees.json"
git init --quiet -b main "$ORPHAN"
git -C "$ORPHAN" config user.email "test@test.com"
git -C "$ORPHAN" config user.name "Test"
mkdir -p "$ORPHAN/wiki"
echo one > "$ORPHAN/wiki/Project-Status.md"
git -C "$ORPHAN" add wiki
git -C "$ORPHAN" commit --quiet -m seed
echo two > "$ORPHAN/wiki/Project-Status.md"

OUT=$(_WTR_REPO_ROOT="$REPO" WTR_TEST_MODE=1 bash -c "
set -uo pipefail
source '${REGISTRY_LIB}'
_cmd_reap --ttl-min 0 --clean-generated-wiki
" 2>&1)
RC=$?

if [[ "$RC" -eq 0 && "$(cat "$ORPHAN/wiki/Project-Status.md" 2>/dev/null)" == "two" ]] \
   && echo "$OUT" | grep -qF "kept (not recorded as created by the engine): wiki-only"; then
  echo "Results: 1 passed, 0 failed"
else
  echo "  FAIL: the flag changed or removed an unrecorded folder (rc=$RC)"
  echo "$OUT"
  echo "Results: 0 passed, 1 failed"
  exit 1
fi
