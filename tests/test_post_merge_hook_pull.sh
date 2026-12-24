#!/usr/bin/env bash
# tests/test_post_merge_hook_pull.sh — tests for the auto_pull step of
# scripts/post-merge-hook.sh, which ships as scripts/lib/auto-pull-step.sh.
#
# Run: bash tests/test_post_merge_hook_pull.sh
# Expects: all assertions pass, exit 0
#
# The folder this step runs in is the person's own project. It may only
# fast-forward the default branch; in every other case it says what is in the
# way and leaves branch, commits, index and files as they were.
#
# These tests source and call the *shipping* function (never a pasted copy;
# tests/test_no_heredoc_hook_copies.sh guards that).
#
# Hermetic: throwaway repo pairs under `mktemp -d`. `gh` is stubbed on PATH for
# the whole file, `_REPO` is a fixture string, team-log writes go through the
# auto_pull_step_teamlog seam, and AUTONOMOUS_TEAM_STATE_DIR is a temp dir.

set -uo pipefail

REAL_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The shipping lib, sourced as-is — no copy, no heredoc.
# shellcheck source=scripts/lib/auto-pull-step.sh
source "${REAL_REPO_ROOT}/scripts/lib/auto-pull-step.sh"

PASS=0
FAIL=0
FIXTURES=()

TMP_STATE="$(mktemp -d)"
FIXTURES+=("$TMP_STATE")
export AUTONOMOUS_TEAM_STATE_DIR="$TMP_STATE/state"
mkdir -p "$AUTONOMOUS_TEAM_STATE_DIR"
_REPO="fixture-org/fixture-repo"

# Do not remove this stub: a real `gh` with no --repo override would fall back
# to the invoking directory's git remote.
GH_STUB_DIR="$TMP_STATE/bin"
mkdir -p "$GH_STUB_DIR"
GH_CALL_LOG="$TMP_STATE/gh-calls.txt"
: > "$GH_CALL_LOG"
cat > "$GH_STUB_DIR/gh" <<'GHSTUB'
#!/usr/bin/env bash
echo "$*" >> "${GH_CALL_LOG:?GH_CALL_LOG must be set for the gh stub}"
case "$*" in
  *"issue create"*) echo "https://github.com/fixture-org/fixture-repo/issues/1" ;;
  *"issue list"*)   echo "null" ;;
esac
exit 0
GHSTUB
chmod +x "$GH_STUB_DIR/gh"
export GH_CALL_LOG
export PATH="$GH_STUB_DIR:$PATH"

TEAMLOG=""
auto_pull_step_teamlog() { printf 'TEAMLOG: %s\n' "$1" >> "$TEAMLOG"; }

cleanup() {
  local d
  for d in "${FIXTURES[@]:-}"; do
    [[ -n "$d" && -d "$d" ]] && rm -rf -- "$d"
  done
}
trap cleanup EXIT

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

assert_contains() {
  if printf '%s' "$2" | grep -qF -- "$3"; then pass "$1"; else fail "$1 — expected to find: $3 in: $2"; fi
}
assert_eq() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 — got [$2], expected [$3]"; fi; }
assert_ne() { if [[ "$2" != "$3" ]]; then pass "$1"; else fail "$1 — got [$2], expected anything else"; fi; }

# ── Fixtures ──────────────────────────────────────────────────────────────────

# Builds $T_ORIGIN / $T_LOCAL (both hold file1.txt) and an empty team log.
new_fixture() {
  local t
  t="$(mktemp -d)"
  FIXTURES+=("$t")
  T_ORIGIN="$t/origin"
  T_LOCAL="$t/local"
  TEAMLOG="$t/teamlog.txt"
  : > "$TEAMLOG"
  rm -f "$AUTONOMOUS_TEAM_STATE_DIR"/auto-pull-blocked*
  git init --initial-branch=main -q "$T_ORIGIN"
  git -C "$T_ORIGIN" config user.email "test@test.com"
  git -C "$T_ORIGIN" config user.name "Test"
  printf 'alpha\nbeta\ngamma\n' > "$T_ORIGIN/file1.txt"
  git -C "$T_ORIGIN" add .
  git -C "$T_ORIGIN" commit -m init -q
  git clone "$T_ORIGIN" "$T_LOCAL" -q --local
  git -C "$T_LOCAL" config user.email "test@test.com"
  git -C "$T_LOCAL" config user.name "Test"
}

# advance_origin <path> <content>
advance_origin() {
  printf '%s\n' "$2" > "$T_ORIGIN/$1"
  git -C "$T_ORIGIN" add -- "$1"
  git -C "$T_ORIGIN" commit -m "advance $1" -q
}

run_step() {
  OUT="$(auto_pull_step "$T_LOCAL" 2>&1)" && RC=0 || RC=$?
  COMBINED="$OUT
$(cat "$TEAMLOG" 2>/dev/null || true)"
}

head_of() { git -C "$1" rev-parse HEAD; }
branch_of() { git -C "$1" branch --show-current; }

# Branch, commit, index, every file and the stash list.
snapshot() {
  ( cd "$1" && git branch --show-current && git rev-parse HEAD && git ls-files -s \
    && git stash list && find . -type f ! -path './.git/*' -exec sha256sum {} + | sort )
}

# expect_untouched <label> <snapshot-before>
expect_untouched() { assert_eq "$1: the folder is byte for byte as before" "$(snapshot "$T_LOCAL")" "$2"; }

echo "Test 1: clean fast-forward"
new_fixture
advance_origin newfile.txt new
run_step
assert_eq "test1: returns 0" "$RC" "0"
assert_contains "test1: says it pulled" "$COMBINED" "auto-pull: pulled main successfully"
assert_eq "test1: HEAD matches origin" "$(head_of "$T_LOCAL")" "$(head_of "$T_ORIGIN")"

echo "Test 2: an untracked file is in the way"
new_fixture
advance_origin conflict.txt from-origin
echo local-notes > "$T_LOCAL/conflict.txt"
BEFORE="$(snapshot "$T_LOCAL")"
run_step
assert_eq "test2: returns 1" "$RC" "1"
assert_contains "test2: says it was left out" "$COMBINED" "auto-pull SKIPPED"
assert_contains "test2: names the file" "$COMBINED" "conflict.txt"
expect_untouched test2 "$BEFORE"

echo "Test 3: an ignored file is in the way"
new_fixture
advance_origin secret.txt from-origin
echo "secret.txt" >> "$T_LOCAL/.git/info/exclude"
echo mine > "$T_LOCAL/secret.txt"
BEFORE="$(snapshot "$T_LOCAL")"
run_step
assert_ne "test3: not reported as pulled" "$RC" "0"
expect_untouched test3 "$BEFORE"

echo "Test 4: a changed file is in the way, even where the changes would not overlap"
new_fixture
advance_origin file1.txt $'alpha-upstream\nbeta\ngamma'
printf 'alpha\nbeta\ngamma-local\n' > "$T_LOCAL/file1.txt"
BEFORE="$(snapshot "$T_LOCAL")"
run_step
assert_eq "test4: returns 1" "$RC" "1"
assert_contains "test4: says how far behind" "$COMBINED" "1 commit(s) behind origin/main"
expect_untouched test4 "$BEFORE"

echo "Test 5: feature branch, clean tree"
new_fixture
advance_origin newfile.txt new
git -C "$T_LOCAL" checkout -q -b feature/mine
BEFORE="$(snapshot "$T_LOCAL")"
run_step
assert_eq "test5: returns 1" "$RC" "1"
assert_contains "test5: says where the folder is" "$COMBINED" "on branch 'feature/mine', not 'main'"
expect_untouched test5 "$BEFORE"

echo "Test 6: feature branch with changed, staged and untracked files"
new_fixture
git -C "$T_LOCAL" checkout -q -b feature/dirty
echo more >> "$T_LOCAL/file1.txt"
echo staged > "$T_LOCAL/staged.txt"; git -C "$T_LOCAL" add staged.txt
echo loose > "$T_LOCAL/loose.txt"
BEFORE="$(snapshot "$T_LOCAL")"
run_step
assert_eq "test6: returns 1, so the hook carries on" "$RC" "1"
expect_untouched test6 "$BEFORE"

echo "Test 7: already current"
new_fixture
run_step
assert_eq "test7: returns 0" "$RC" "0"
assert_eq "test7: nothing in the team log" "$(cat "$TEAMLOG")" ""

echo "Test 8: the remote has no main any more"
new_fixture
advance_origin second.txt second
git -C "$T_LOCAL" fetch -q origin main
git -C "$T_ORIGIN" branch -m main trunk
git -C "$T_LOCAL" commit -q --allow-empty -m "local only"
BEFORE="$(snapshot "$T_LOCAL")"
run_step
assert_ne "test8: not reported as pulled" "$RC" "0"
expect_untouched test8 "$BEFORE"

echo "Test 9: main has unpushed commits"
new_fixture
advance_origin second.txt second
git -C "$T_LOCAL" commit -q --allow-empty -m "local only"
BEFORE="$(snapshot "$T_LOCAL")"
run_step
assert_eq "test9: returns 1" "$RC" "1"
assert_contains "test9: says nothing was changed" "$COMBINED" "nothing was changed"
expect_untouched test9 "$BEFORE"

echo "Test 10: escalation fires once, and the marker clears after a later pull"
new_fixture
advance_origin file1.txt upstream
echo local > "$T_LOCAL/file1.txt"
: > "$GH_CALL_LOG"
run_step
assert_contains "test10: needs-boss warning" "$COMBINED" "needs-boss"
assert_contains "test10: opened a Bug Issue" "$(cat "$GH_CALL_LOG")" "issue create"
FIRST="$(wc -l < "$GH_CALL_LOG")"
run_step
assert_contains "test10: second call says already reported" "$COMBINED" "already reported"
assert_eq "test10: no second Issue" "$(wc -l < "$GH_CALL_LOG")" "$FIRST"
git -C "$T_LOCAL" show HEAD:file1.txt > "$T_LOCAL/file1.txt"
run_step
assert_eq "test10: pulls once nothing is in the way" "$RC" "0"
[[ ! -e "$AUTONOMOUS_TEAM_STATE_DIR/auto-pull-blocked-modified" ]] \
  && pass "test10: marker cleared" || fail "test10: marker cleared"

# ── Test 13: auto_pull_recover_modified's own gates. The step no longer calls
# it; the library stays until it is archived, so its refusals stay covered.
# shellcheck source=scripts/lib/auto-pull-stash-recover.sh
source "${REAL_REPO_ROOT}/scripts/lib/auto-pull-stash-recover.sh"
echo "Test 13: Pre-flight gates decline cleanly (bound, mid-merge, staged index)"

echo "  13a: collision set over the bound (21 files)"
new_fixture
for i in $(seq -w 1 21); do printf 'v1\n' > "$T_ORIGIN/bulk-$i.txt"; done
git -C "$T_ORIGIN" add -A
git -C "$T_ORIGIN" commit -qm "add 21 files"
git -C "$T_LOCAL" pull -q --ff-only origin main
for i in $(seq -w 1 21); do printf 'upstream-v2\n' > "$T_ORIGIN/bulk-$i.txt"; done
git -C "$T_ORIGIN" commit -aqm "advance 21 files"
for i in $(seq -w 1 21); do printf 'local-v2\n' > "$T_LOCAL/bulk-$i.txt"; done
BEFORE="$(snapshot "$T_LOCAL")"
auto_pull_recover_modified "$T_LOCAL" && REC_RC=0 || REC_RC=$?
assert_ne "13a: bound-exceeded collision declines" "$REC_RC" "0"
assert_contains "13a: reports the bound" "$AUTO_PULL_STASH_SUMMARY" "over the bound of 20"
expect_untouched 13a "$BEFORE"

echo "  13b: repo mid-merge/rebase/cherry-pick"
new_fixture
advance_origin file1.txt upstream
echo local > "$T_LOCAL/file1.txt"
touch "$T_LOCAL/.git/MERGE_HEAD"
BEFORE="$(snapshot "$T_LOCAL" 2>/dev/null)"
auto_pull_recover_modified "$T_LOCAL" && REC_RC=0 || REC_RC=$?
assert_ne "13b: mid-merge collision declines" "$REC_RC" "0"
assert_contains "13b: reports mid-merge/rebase/cherry-pick" "$AUTO_PULL_STASH_SUMMARY" "mid-merge"
assert_eq "13b: unchanged" "$(snapshot "$T_LOCAL" 2>/dev/null)" "$BEFORE"
rm -f "$T_LOCAL/.git/MERGE_HEAD"

echo "  13c: staged-but-uncommitted index entries present"
new_fixture
advance_origin file1.txt upstream
echo local > "$T_LOCAL/file1.txt"
git -C "$T_LOCAL" add file1.txt
BEFORE="$(snapshot "$T_LOCAL")"
auto_pull_recover_modified "$T_LOCAL" && REC_RC=0 || REC_RC=$?
assert_ne "13c: staged-index collision declines" "$REC_RC" "0"
assert_contains "13c: reports staged entries" "$AUTO_PULL_STASH_SUMMARY" "staged"
expect_untouched 13c "$BEFORE"

echo "Test 14: The colliding set comes from plumbing (AC-10)"
if grep -nE 'grep -A20|following files' "${REAL_REPO_ROOT}/scripts/lib/auto-pull-stash-recover.sh" >/dev/null 2>&1; then
  fail "AC-10: scripts/lib/auto-pull-stash-recover.sh derives the collision set from git's prose"
else
  pass "AC-10: scripts/lib/auto-pull-stash-recover.sh derives the collision set from plumbing only"
fi

echo "Test 15: No filename is hardcoded in the implementation (AC-4)"
if grep -nE 'config\.json|CLAUDE\.md|agent-profiles' "${REAL_REPO_ROOT}/scripts/lib/auto-pull-stash-recover.sh" >/dev/null 2>&1; then
  fail "AC-4: scripts/lib/auto-pull-stash-recover.sh names a specific file"
else
  pass "AC-4: scripts/lib/auto-pull-stash-recover.sh is file-agnostic"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
echo "PRESUM: pass"
