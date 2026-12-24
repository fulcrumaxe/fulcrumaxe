#!/usr/bin/env bash
# test_reaper_safety_gates.sh — Gate 1 safety tests for the worktree reaper.
#
# A folder under .claude/worktrees that the registry never recorded and git does
# not know as a worktree may be the person's own, so reap lists it and keeps it,
# whatever is in it. The project folder itself is never moved off its branch.
#
# Exit code: 0 = all tests passed, 1 = one or more failed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT_REAL="$(cd "$SCRIPT_DIR/.." && pwd)"
REGISTRY_LIB="${REPO_ROOT_REAL}/scripts/lib/worktree-registry.sh"

PASS=0
FAIL=0
_pass() { echo "  PASS: $1"; ((PASS++)) || true; }
_fail() { echo "  FAIL: $1"; ((FAIL++)) || true; }
_assert_contains() { echo "$1" | grep -qF -- "$2" && _pass "$3" || _fail "$3 (missing: '$2')"; }

TMPDIR_ROOT=$(mktemp -d)
trap 'rm -rf "$TMPDIR_ROOT"' EXIT

ORIGIN="${TMPDIR_ROOT}/origin.git"
REPO="${TMPDIR_ROOT}/repo"
git init --quiet --bare "$ORIGIN"
git init --quiet -b main "$REPO"
git -C "$REPO" config user.email "test@test.com"
git -C "$REPO" config user.name "Test"
printf '.claude/\n.autonomous-team/\n' > "$REPO/.gitignore"
echo hello > "$REPO/README.md"
git -C "$REPO" add .gitignore README.md
git -C "$REPO" commit --quiet -m init
git -C "$REPO" remote add origin "$ORIGIN"
git -C "$REPO" push --quiet -u origin main

WORKTREES_DIR="${REPO}/.claude/worktrees"
ARCHIVE_DIR="${REPO}/archive/orphan-diffs"
STATE="${REPO}/.autonomous-team"
mkdir -p "$WORKTREES_DIR" "$STATE"
printf '[]\n' > "${STATE}/worktrees.json"

_run_reaper() {
  _WTR_REPO_ROOT="$REPO" WTR_TEST_MODE=1 bash -c "
set -uo pipefail
source '${REGISTRY_LIB}'
_WTR_REPO_ROOT='${REPO}'
_WTR_REGISTRY='${STATE}/worktrees.json'
_WTR_LOCK='${STATE}/worktrees.json.lock'
_WTR_ARCHIVE_DIR='${ARCHIVE_DIR}'
_WTR_WORKTREES_DIR='${WORKTREES_DIR}'
_cmd_reap --ttl-min 0 $*
" 2>&1
}

# A standalone repository inside the worktrees folder, clean and pushed.
_make_repo() {
  local dir="$1"
  git init --quiet -b main "$dir"
  git -C "$dir" config user.email "test@test.com"
  git -C "$dir" config user.name "Test"
  git -C "$dir" remote add origin "$ORIGIN"
  echo content > "$dir/file.txt"
  git -C "$dir" add file.txt
  git -C "$dir" commit --quiet -m initial
  git -C "$dir" push --quiet --force origin "HEAD:refs/heads/x-$(basename "$dir")"
}

# Every byte and name under a folder.
_snapshot() { (cd "$1" && find . -type f -not -path '*/.git/*' -print0 | sort -z | xargs -0 sha256sum); }

echo ""
echo "=== Test 1: unrecorded folders are listed and kept, whatever is in them ==="
_make_repo "$WORKTREES_DIR/clean"
_make_repo "$WORKTREES_DIR/dirty";     echo more >> "$WORKTREES_DIR/dirty/file.txt"
_make_repo "$WORKTREES_DIR/unpushed";  echo more >> "$WORKTREES_DIR/unpushed/file.txt"
git -C "$WORKTREES_DIR/unpushed" commit --quiet -am local
_make_repo "$WORKTREES_DIR/untracked"; echo notes > "$WORKTREES_DIR/untracked/notes.txt"
# Not a repository at all: `git -C` answers for the project, which ignores
# .claude/, so this folder used to look clean and was removed.
mkdir -p "$WORKTREES_DIR/plain"; echo precious > "$WORKTREES_DIR/plain/precious.txt"

BEFORE=$(_snapshot "$WORKTREES_DIR")
OUT_DRY=$(_run_reaper --dry-run)
OUT=$(_run_reaper)
RC=$?
[[ "$RC" -eq 0 ]] && _pass "reap exits 0" || _fail "reap exits 0 (rc=$RC): $OUT"
[[ "$(_snapshot "$WORKTREES_DIR")" == "$BEFORE" ]] \
  && _pass "every file is still there, byte for byte" || _fail "something under worktrees changed"
for id in clean dirty unpushed untracked plain; do
  _assert_contains "$OUT" "kept (not recorded as created by the engine): $id" "$id is listed as kept"
  _assert_contains "$OUT_DRY" "kept (not recorded as created by the engine): $id" "$id is listed by --dry-run too"
done
[[ ! -e "$ARCHIVE_DIR" ]] && _pass "nothing is written into the project" || _fail "reap created $ARCHIVE_DIR"

echo ""
echo "=== Test 2: the project folder stays on the person's branch ==="
git -C "$REPO" switch --quiet -c my-feature
echo committed > "$REPO/mine.txt"; git -C "$REPO" add mine.txt; git -C "$REPO" commit --quiet -m mine
HEAD_BEFORE=$(git -C "$REPO" rev-parse HEAD)
OUT=$(_run_reaper)
[[ "$(git -C "$REPO" branch --show-current)" == "my-feature" && "$(git -C "$REPO" rev-parse HEAD)" == "$HEAD_BEFORE" ]] \
  && _pass "branch and commit unchanged, with a clean tree" || _fail "the project folder was moved"
_assert_contains "$OUT" "the project folder is on branch 'my-feature', not 'main'" "it says where the folder is"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
