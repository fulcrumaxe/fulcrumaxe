#!/usr/bin/env bash
# tests/test_own_folder_untouched.sh — the project folder is the person's.
#
# Each step the engine runs against that folder is run in each state it may find
# there. Afterwards branch, HEAD, index, every file and every local commit are
# the same, byte for byte. Throwaway repositories only.
#
# Steps: the post-merge auto-pull, post-agent-hook step 7b, the start-the-day
# sync, and the worktree reaper.

set -uo pipefail

REAL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export AUTONOMOUS_TEAM_STATE_DIR="$TMP/state"
mkdir -p "$TMP/state" "$TMP/bin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/gh"
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"
export GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@t.com GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@t.com

# The scripts each step needs, committed into the project like an install.
SEED="$TMP/seed"
mkdir -p "$SEED/scripts/lib"
cp "$REAL/scripts/lib/own-folder.sh" "$REAL/scripts/lib/repo-root-resolve.sh" \
  "$REAL/scripts/lib/project-root.sh" "$REAL/scripts/lib/fx-paths.sh" "$SEED/scripts/lib/"
printf '#!/usr/bin/env bash\nexit 0\n' > "$SEED/scripts/rotate-team-log.sh"
STD="$REAL/scripts/start-the-day.sh"
{
  echo 'set -uo pipefail'
  echo 'SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"'
  echo 'REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"'
  echo 'cd "$REPO_ROOT"; MUSE_MODE=false; OWN_ROOT="$REPO_ROOT"'
  echo 'source "$SCRIPT_DIR/lib/repo-root-resolve.sh"'
  sed -n '/^echo "## 1\. Sync to fresh main"$/,/^echo "## 1b\./{/^echo "## 1b\./!p;}' "$STD"
} > "$SEED/scripts/sync.sh"
{
  echo 'set -uo pipefail'
  echo 'fx_project_is_trusted_main() { return 0; }'
  sed -n '/^# ── 7b\. /,/^hook_event_finish/{/^hook_event_finish/!p;}' "$REAL/scripts/post-agent-hook.sh"
} > "$SEED/scripts/step7b.sh"
for f in sync.sh step7b.sh; do
  grep -q 'own_folder_on_default' "$SEED/scripts/$f" || { echo "  FAIL: could not cut $f from the shipped script"; exit 1; }
done
printf '.autonomous-team/\n.claude/\n' > "$SEED/.gitignore"
printf 'one\ntwo\n' > "$SEED/file.txt"

# new_project <default-branch>: sets $P, a clone that is behind its origin.
N=0
new_project() {
  N=$((N + 1))
  local origin="$TMP/origin$N"
  cp -r "$SEED" "$origin"
  git -C "$origin" init -q -b "$1"
  git -C "$origin" add -A
  git -C "$origin" commit -qm seed
  P="$TMP/project$N"
  git clone -q "$origin" "$P"
  echo upstream > "$origin/upstream.txt"
  git -C "$origin" add upstream.txt
  git -C "$origin" commit -qm upstream
}

# commit_locally <dir>: an unpushed commit, so nothing may be fast-forwarded either.
commit_locally() {
  echo mine > "$1/mine.txt"
  git -C "$1" add mine.txt
  git -C "$1" commit -qm "local, not pushed"
}

# uncommitted <dir>: a changed, a staged and an untracked file.
uncommitted() {
  echo changed >> "$1/file.txt"
  echo staged > "$1/staged.txt"; git -C "$1" add staged.txt
  echo loose > "$1/loose.txt"
}

snapshot() {
  (cd "$1" && git branch --show-current && git rev-parse HEAD && git ls-files -s && git stash list \
    && git for-each-ref refs/heads \
    && find . -type f ! -path './.git/*' ! -path './.git' ! -path './.autonomous-team/*' ! -path './.claude/*' \
         -exec sha256sum {} + | sort)
}

step_auto_pull() {
  _REPO=x/y bash -c "source '$REAL/scripts/lib/auto-pull-step.sh'; _REPO=x/y; auto_pull_step_teamlog() { :; }; auto_pull_step '$1'"
}
step_post_agent() {
  (cd "$1" && PROJECT_ROOT="$1" SCRIPT_DIR="$1/scripts" ROLE=executor VERDICT=done WORKTREE_ID="" bash "$1/scripts/step7b.sh")
}
step_start_the_day() { (cd "$1" && bash "$1/scripts/sync.sh"); }
step_reap() {
  mkdir -p "$1/.autonomous-team"
  _WTR_REPO_ROOT="$1" bash -c "source '$REAL/scripts/lib/worktree-registry.sh'; _cmd_reap --ttl-min 0"
}

# check <state> <dir>
check() {
  local step before
  for step in auto_pull post_agent start_the_day reap; do
    before="$(snapshot "$2")"
    "step_$step" "$2" > "$TMP/out" 2>&1
    if [[ "$(snapshot "$2")" == "$before" ]]; then
      pass "$1: $step changed nothing"
    else
      fail "$1: $step changed the folder"; cat "$TMP/out"
    fi
  done
}

new_project main; git -C "$P" switch -qc my-feature; commit_locally "$P"; uncommitted "$P"
check "feature branch with uncommitted, staged and untracked files" "$P"

new_project trunk; commit_locally "$P"; uncommitted "$P"
check "default branch called trunk, with local work" "$P"

new_project main; git -C "$P" switch -q --detach; uncommitted "$P"
check "detached HEAD" "$P"

new_project main; commit_locally "$P"
check "main with an unpushed commit" "$P"

new_project main; git -C "$P" worktree add -q "$TMP/linked$N" -b side; commit_locally "$TMP/linked$N"; uncommitted "$TMP/linked$N"
check "linked worktree" "$TMP/linked$N"

# A rebase that stopped on a conflict: HEAD is detached and work is half applied.
new_project main
echo mine > "$P/file.txt"; git -C "$P" commit -qam mine
echo theirs > "$TMP/origin$N/file.txt"; git -C "$TMP/origin$N" commit -qam theirs
git -C "$P" fetch -q origin
git -C "$P" rebase origin/main >/dev/null 2>&1
[[ -d "$P/.git/rebase-merge" ]] || fail "setup: no rebase in progress"
check "rebase in progress" "$P"

# The two ways a plain fast-forward would still take something from the folder.
forward() { bash -c "source '$REAL/scripts/lib/own-folder.sh'; own_folder_fast_forward '$1'" > "$TMP/out" 2>&1; }

new_project main
echo '.env' >> "$P/.git/info/exclude"; echo SECRET > "$P/.env"
echo upstream > "$TMP/origin$N/.env"
git -C "$TMP/origin$N" add -f .env; git -C "$TMP/origin$N" commit -qm env
if ! forward "$P" && [[ "$(cat "$P/.env")" == SECRET ]]; then
  pass "behind main: an ignored .env is not replaced by upstream's"
else
  fail "behind main: the ignored .env was replaced"; cat "$TMP/out"
fi

new_project main
git -C "$P" config merge.autostash true
echo upstream > "$TMP/origin$N/file.txt"; git -C "$TMP/origin$N" commit -qam upstream2
echo 'my edit' > "$P/file.txt"
before="$(snapshot "$P")"
if ! forward "$P" && [[ "$(snapshot "$P")" == "$before" ]]; then
  pass "merge.autostash set: nothing is stashed"
else
  fail "merge.autostash set: the folder changed"; cat "$TMP/out"
fi

# An inherited GIT_DIR must not send the check to another repository.
new_project main; git -C "$P" switch -qc elsewhere
if GIT_DIR="$TMP/origin$N/.git" bash -c "source '$REAL/scripts/lib/own-folder.sh'; own_folder_on_default '$P'" > "$TMP/out"; then
  fail "GIT_DIR sent the branch check to another repository"
elif grep -q "branch 'elsewhere'" "$TMP/out"; then
  pass "GIT_DIR does not move the branch check"
else
  fail "GIT_DIR: unexpected message"; cat "$TMP/out"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
