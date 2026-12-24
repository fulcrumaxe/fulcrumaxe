#!/usr/bin/env bash
# tests/test_post_agent_hook_recovery.sh — step 7b of scripts/post-agent-hook.sh.
#
# When the project folder is not on its default branch after an agent, the hook
# says so and changes nothing. The step is cut out of the shipped script by its
# markers and run against throwaway repositories; it is never a pasted copy.
#
# Run: bash tests/test_post_agent_hook_recovery.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$REPO_ROOT/scripts/post-agent-hook.sh"

PASS=0
FAIL=0
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/scripts/lib"
cp "$REPO_ROOT"/scripts/lib/{own-folder,project-root,fx-paths}.sh "$TMP/scripts/lib/"
printf '#!/usr/bin/env bash\necho "$*" >> "%s/teamlog"\n' "$TMP" > "$TMP/scripts/rotate-team-log.sh"

{
  echo 'set -uo pipefail'
  echo 'fx_project_is_trusted_main() { return 0; }'
  sed -n '/^# ── 7b\. /,/^hook_event_finish/{/^hook_event_finish/!p;}' "$HOOK"
} > "$TMP/step.sh"
grep -q 'own_folder_on_default' "$TMP/step.sh" || { echo "  FAIL: step 7b not found in $HOOK"; exit 1; }

# new_repo <dir>: a repository on main with one commit.
new_repo() {
  git init -q -b main "$1"
  git -C "$1" config user.email t@t.com
  git -C "$1" config user.name T
  echo init > "$1/file.txt"
  git -C "$1" add .
  git -C "$1" commit -qm init
}

# Branch, commit, index and every file.
snapshot() {
  (cd "$1" && git branch --show-current && git rev-parse HEAD && git ls-files -s && git status --porcelain \
    && find . -type f ! -path './.git/*' -exec sha256sum {} + | sort)
}

run_step() {
  : > "$TMP/teamlog"
  OUT=$(cd "$1" && PROJECT_ROOT="$1" SCRIPT_DIR="$TMP/scripts" ROLE=executor VERDICT=done WORKTREE_ID="" bash "$TMP/step.sh" 2>&1)
  RC=$?
}

# expect <label> <repo> <needle>: warned, rc 0, nothing changed.
expect() {
  local before
  before=$(snapshot "$2")
  run_step "$2"
  [[ $RC -eq 0 && "$(snapshot "$2")" == "$before" ]] && pass "$1: rc 0, nothing changed" || fail "$1: rc=$RC or the folder changed: $OUT"
  grep -qF -- "$3" "$TMP/teamlog" && pass "$1: one line in the team log" || fail "$1: team log lacks '$3': $(cat "$TMP/teamlog")"
}

echo "Test 1: feature branch with changed, staged and untracked files"
new_repo "$TMP/r1"
git -C "$TMP/r1" switch -qc my-feature
echo more >> "$TMP/r1/file.txt"
echo staged > "$TMP/r1/staged.txt"; git -C "$TMP/r1" add staged.txt
echo loose > "$TMP/r1/loose.txt"
expect test1 "$TMP/r1" "on branch 'my-feature', not 'main'"

echo "Test 2: detached HEAD"
new_repo "$TMP/r2"
git -C "$TMP/r2" switch -q --detach
expect test2 "$TMP/r2" "a detached HEAD"

echo "Test 3: the default branch has another name"
new_repo "$TMP/r3"
git -C "$TMP/r3" branch -m main trunk
git clone -q "$TMP/r3" "$TMP/r3c"
run_step "$TMP/r3c"
[[ $RC -eq 0 && ! -s "$TMP/teamlog" ]] && pass "test3: on trunk, the default: silent" || fail "test3: $OUT $(cat "$TMP/teamlog")"

echo "Test 4: linked worktree"
new_repo "$TMP/r4"
git -C "$TMP/r4" worktree add -q "$TMP/r4-wt" -b side
before=$(snapshot "$TMP/r4-wt")
run_step "$TMP/r4-wt"
[[ $RC -eq 0 && ! -s "$TMP/teamlog" && "$(snapshot "$TMP/r4-wt")" == "$before" ]] && pass "test4: skipped" || fail "test4: $OUT"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
echo "PRESUM: pass"
