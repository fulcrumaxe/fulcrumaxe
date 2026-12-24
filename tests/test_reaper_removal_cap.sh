#!/usr/bin/env bash
# test_reaper_removal_cap.sh — D#1917 acceptance tests (items 1-7).
#
# WORKTREE_REAP_MAX_PER_PASS bounds Step 6, the only step that removes
# folders (removal_cap / removed_this_pass). Step 5 lists unrecorded folders
# and keeps them, so they use none of the budget.
#
# Every fixture is a throwaway git repo under $TMPDIR -- never this checkout.
# No item removes a directory the test did not itself create.
#
# Exit code: 0 = all tests passed, 1 = one or more failed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT_REAL="$(cd "$SCRIPT_DIR/.." && pwd)"
REGISTRY_LIB="${REPO_ROOT_REAL}/scripts/lib/worktree-registry.sh"

# ---------------------------------------------------------------------------
# Minimal test framework (matches tests/test_reaper_git_tracked_removal.sh)
# ---------------------------------------------------------------------------
PASS=0
FAIL=0

_pass() { echo "  PASS: $1"; ((PASS++)) || true; }
_fail() { echo "  FAIL: $1"; ((FAIL++)) || true; }

_assert_exit0()        { [[ "$1" -eq 0 ]] && _pass "$2" || _fail "$2 (exit=$1)"; }
_assert_contains()     { echo "$1" | grep -qF "$2" && _pass "$3" || _fail "$3 (missing: '$2')"; }
_assert_not_contains() { ! echo "$1" | grep -qF -- "$2" && _pass "$3" || _fail "$3 (unexpected: '$2')"; }
_assert_eq()            { [[ "$1" == "$2" ]] && _pass "$3" || _fail "$3 (got '$1', expected '$2')"; }
_assert_dir_exists()    { [[ -d "$1" ]] && _pass "$2" || _fail "$2 (missing dir: $1)"; }
_assert_dir_missing()   { [[ ! -d "$1" ]] && _pass "$2" || _fail "$2 (should not exist: $1)"; }
_assert_file_missing()  { [[ ! -f "$1" ]] && _pass "$2" || _fail "$2 (should not exist: $1)"; }

# ===========================================================================
# Item 1: the old git-tracked-only variable name is fully retired.
# ===========================================================================
echo ""
echo "=== Item 1: gt_removal_cap is gone; a step-neutral name replaces it ==="

if grep -qn 'gt_removal_cap' "$REGISTRY_LIB"; then
  _fail "Item 1: gt_removal_cap still present in ${REGISTRY_LIB}"
else
  _pass "Item 1: grep for gt_removal_cap returns nothing"
fi

if grep -qn 'git_tracked_removed_this_pass' "$REGISTRY_LIB"; then
  _fail "Item 1: git_tracked_removed_this_pass still present in ${REGISTRY_LIB}"
else
  _pass "Item 1: grep for git_tracked_removed_this_pass returns nothing"
fi

if grep -qn 'local removal_cap=' "$REGISTRY_LIB" && grep -qn 'local removed_this_pass=' "$REGISTRY_LIB"; then
  _pass "Item 1: step-neutral removal_cap / removed_this_pass are present"
else
  _fail "Item 1: expected step-neutral removal_cap / removed_this_pass not found"
fi

# ===========================================================================
# Fixture plumbing (mirrors tests/test_reaper_git_tracked_removal.sh)
# ===========================================================================
TMPDIR_ROOT=$(mktemp -d /tmp/test-wtr-removal-cap-XXXXXX)
trap 'rm -rf "$TMPDIR_ROOT"' EXIT

ORIGIN="$TMPDIR_ROOT/origin.git"
git init --quiet --bare "$ORIGIN"

REPO="$TMPDIR_ROOT/repo"
git init --quiet -b main "$REPO"
git -C "$REPO" config user.email "test@test.com"
git -C "$REPO" config user.name "Test"
echo hello > "$REPO/README.md"
git -C "$REPO" add README.md
git -C "$REPO" commit --quiet -m init
git -C "$REPO" remote add origin "$ORIGIN"
git -C "$REPO" push --quiet -u origin main

WORKTREES_DIR="${REPO}/.claude/worktrees"
ARCHIVE_DIR="${REPO}/archive/orphan-diffs"
AUTONOMOUS_TEAM_DIR="${REPO}/.autonomous-team"
AUDIT_DIR="${TMPDIR_ROOT}/state-dir"
mkdir -p "$WORKTREES_DIR" "$ARCHIVE_DIR" "$AUTONOMOUS_TEAM_DIR" "$AUDIT_DIR"
printf '[]\n' > "${AUTONOMOUS_TEAM_DIR}/worktrees.json"

OLD_TS="202001010000"

# _add_wt <id> -- a real `git worktree add`, aged past any TTL used below.
# Step 6 (git-tracked removal) candidate. Matches
# test_reaper_git_tracked_removal.sh's fixture helper.
_add_wt() {
  local id="$1"
  git -C "$REPO" worktree add -q "${WORKTREES_DIR}/${id}" -b "branch-${id}" >/dev/null 2>&1
  touch -t "$OLD_TS" "${WORKTREES_DIR}/${id}"
  # The reaper removes only trees the registry recorded.
  python3 - "${AUTONOMOUS_TEAM_DIR}/worktrees.json" "$id" <<'PY'
import json, sys
path, wid = sys.argv[1], sys.argv[2]
rows = json.load(open(path))
rows.append({"worktree_id": wid, "status": "orphaned", "path": ".claude/worktrees/" + wid})
json.dump(rows, open(path, "w"))
PY
}

# _make_step5_clean <dir> -- a standalone git repo directly under
# WORKTREES_DIR, never registered as a linked worktree of $REPO (so it is
# absent from `git worktree list --porcelain`) and absent from the registry
# (worktrees.json is always []). Clean + fully pushed -> Step 5's
# "all four conditions satisfied" removal branch. Matches
# tests/test_reaper_safety_gates.sh's _make_clean_pushed_repo.
_make_step5_clean() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init --quiet
  git -C "$dir" config user.email "test@test.com"
  git -C "$dir" config user.name "Test"
  git -C "$dir" remote add origin "$ORIGIN" 2>/dev/null || true
  echo "content" > "${dir}/file.txt"
  git -C "$dir" add file.txt
  git -C "$dir" commit --quiet -m "initial"
  git -C "$dir" push --quiet --force origin "HEAD:refs/heads/step5-$(basename "$dir")" 2>/dev/null || true
  git -C "$dir" fetch --quiet origin 2>/dev/null || true
}

source "$REGISTRY_LIB"

# _run_reaper <extra _cmd_reap args...> -- runs _cmd_reap in a clean
# subshell against the fixture repo. Captures combined stdout+stderr, since
# the skip-breakdown/candidate/cap-skip lines are stderr and the summary
# line is stdout.
_run_reaper() {
  _WTR_REPO_ROOT="$REPO" \
  _WTR_REGISTRY="${AUTONOMOUS_TEAM_DIR}/worktrees.json" \
  _WTR_LOCK="${AUTONOMOUS_TEAM_DIR}/worktrees.json.lock" \
  _WTR_ARCHIVE_DIR="$ARCHIVE_DIR" \
  _WTR_WORKTREES_DIR="$WORKTREES_DIR" \
  _WTR_AUDIT_DIR="$AUDIT_DIR" \
  _WTR_AUDIT_FILE="${AUDIT_DIR}/audit.jsonl" \
  WTR_TEST_MODE=1 \
  WTR_OPEN_PR_BRANCHES_OVERRIDE="${WTR_OPEN_PR_BRANCHES_OVERRIDE:-}" \
  WTR_OPEN_PR_HEAD_SHAS_OVERRIDE="${WTR_OPEN_PR_HEAD_SHAS_OVERRIDE:-}" \
  WORKTREE_REAP_MAX_PER_PASS="${WORKTREE_REAP_MAX_PER_PASS:-25}" \
    bash -c "
set -uo pipefail
source '${REGISTRY_LIB}'
_WTR_REPO_ROOT='${REPO}'
_WTR_REGISTRY='${AUTONOMOUS_TEAM_DIR}/worktrees.json'
_WTR_LOCK='${AUTONOMOUS_TEAM_DIR}/worktrees.json.lock'
_WTR_ARCHIVE_DIR='${ARCHIVE_DIR}'
_WTR_WORKTREES_DIR='${WORKTREES_DIR}'
_WTR_AUDIT_DIR='${AUDIT_DIR}'
_WTR_AUDIT_FILE='${AUDIT_DIR}/audit.jsonl'
_cmd_reap --ttl-min 1 $*
" 2>&1
}

_reaped_count() {
  echo "$1" | grep '^worktrees:' | grep -oE '[0-9]+ reaped' | grep -oE '^[0-9]+'
}

_step6_cap_skip_names() {
  echo "$1" | grep -E '^  skipped-cap-reached \(git-tracked\): ' \
    | sed -E 's/^  skipped-cap-reached \(git-tracked\): //' \
    | sed -E 's/ \(branch=.*\)$//' \
    | sort
}

# ===========================================================================
# Item 2: under the cap, Step 5 still removes everything, no cap-skip line.
# ===========================================================================
echo ""
echo "=== Item 2: unrecorded folders are never removed, so they use no budget ==="

for i in 1 2 3; do _make_step5_clean "${WORKTREES_DIR}/item2-${i}"; done
_add_wt "item2-s6"

OUT2=$(WORKTREE_REAP_MAX_PER_PASS=1 WTR_OPEN_PR_BRANCHES_OVERRIDE="" _run_reaper --enable-git-tracked-removal)
RC2=$?
_assert_exit0 "$RC2" "Item 2: reaper exits 0"
for i in 1 2 3; do
  _assert_dir_exists "${WORKTREES_DIR}/item2-${i}" "Item 2: item2-${i} kept"
done
_assert_dir_missing "${WORKTREES_DIR}/item2-s6" "Item 2: the recorded worktree got the whole budget"
_assert_eq "$(_reaped_count "$OUT2")" "1" "Item 2: reaped count is 1"

for i in 1 2 3; do rm -rf "${WORKTREES_DIR}/item2-${i}"; done

# ===========================================================================
# Item 4: zero candidates is distinguishable from capped-at-zero.
# ===========================================================================
echo ""
echo "=== Item 4: zero Step-5 candidates reports as zero, not as capped ==="

for i in 1 2 3; do _add_wt "item4-${i}"; done

OUT4=$(WORKTREE_REAP_MAX_PER_PASS=2 WTR_OPEN_PR_BRANCHES_OVERRIDE="" _run_reaper)
RC4=$?
_assert_exit0 "$RC4" "Item 4: reaper exits 0 (no opt-in)"
_assert_eq "$(_reaped_count "$OUT4")" "0" "Item 4: zero dirs removed"
_assert_not_contains "$OUT4" "skipped-cap-reached" "Item 4: zero cap-skip lines"
_assert_contains "$OUT4" "step5-candidates=0" "Item 4: summary states a Step-5 candidate count of 0"

for i in 1 2 3; do
  git -C "$REPO" worktree remove --force "${WORKTREES_DIR}/item4-${i}" >/dev/null 2>&1 || true
done

# ===========================================================================
# Item 7: dry-run and real agree on which recorded candidates are cap-skipped.
# ===========================================================================
echo ""
echo "=== Item 7: dry-run and real agree on which candidates are cap-skipped ==="

_add_wt "item7-1"
_add_wt "item7-2"
_add_wt "item7-3"

OUT7_DRY=$(WORKTREE_REAP_MAX_PER_PASS=2 WTR_OPEN_PR_BRANCHES_OVERRIDE="" _run_reaper --dry-run --enable-git-tracked-removal)
_assert_dir_exists "${WORKTREES_DIR}/item7-1" "Item 7: --dry-run removed nothing"
OUT7_REAL=$(WORKTREE_REAP_MAX_PER_PASS=2 WTR_OPEN_PR_BRANCHES_OVERRIDE="" _run_reaper --enable-git-tracked-removal)

_assert_eq "$(_step6_cap_skip_names "$OUT7_DRY")" "$(_step6_cap_skip_names "$OUT7_REAL")" \
  "Item 7: cap-skipped basenames identical, dry-run vs real"

# ===========================================================================
# Summary
# ===========================================================================
echo ""
echo "==========================================="
echo "Results: ${PASS} passed, ${FAIL} failed"
echo "==========================================="

if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
exit 0
