#!/usr/bin/env bash
# tests/test_pre_spawn_check_main_checkout.sh
# pre-spawn-check.sh must never discard work in the main checkout. When that checkout is on
# a branch other than the default one it refuses the spawn with a named blocked_reason
# (main_checkout_dirty / main_checkout_off_default) and leaves branch, index, working tree
# and commits exactly as they were. It used to point HEAD at the default branch and
# hard-reset it to origin/<default>, wiping staged and uncommitted work.
#
# HARD RULE: never invokes `claude` or /loop. Runs the real pre-spawn-check.sh from a sandboxed
# git repo (tests/lib/pre-spawn-check-fixture.sh), so nothing touches this repo's checkout.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SCRIPTS_DIR="$REPO_ROOT/scripts"

PASS=0
FAIL=0
ok()   { echo "  [OK]   $1"; ((PASS++)) || true; }
fail() { echo "  [FAIL] $1"; ((FAIL++)) || true; }

TMPDIR_BASE=$(mktemp -d)
trap 'rm -rf "$TMPDIR_BASE"' EXIT
source "$SCRIPT_DIR/lib/pre-spawn-check-fixture.sh"

G() { git -C "$1" -c user.name=t -c user.email=t@example.invalid "${@:2}"; }

# new_repo: a sandboxed workspace that is a git repo on main with one commit holding tracked.txt
# and every sandbox file, so the tree starts clean. The sandbox's own lib dir makes this repo
# the trusted main checkout, which is what arms the check.
new_repo() {
  local ws
  ws=$(make_workspace)
  install_sandbox "$ws"
  # agent_feed.py imports these; the shared fixture does not copy them
  cp "$REPO_ROOT/fx_engine/project_paths.py" "$REPO_ROOT/fx_engine/fx_paths.py" "$ws/fx_engine/"
  mkdir -p "$ws/.autonomous-team"
  echo base > "$ws/tracked.txt"
  git -C "$ws" init -q -b main
  G "$ws" add -A
  G "$ws" commit -q -m base
  echo "$ws"
}

feed_reason_count() {
  local ws="$1" reason="$2"
  python3 -c "
import json, sys
n = 0
try:
    for line in open('$ws/.autonomous-team/agent-feed.jsonl'):
        try:
            d = json.loads(line)
        except Exception:
            continue
        if d.get('event_type') == 'spawn_blocked' and d.get('reason') == '$reason':
            n += 1
except OSError:
    pass
print(n)
"
}

# assert_refused <ws> <reason> <label>
assert_refused() {
  local ws="$1" reason="$2" label="$3"
  if [[ "$(psc_exit "$ws")" == "1" ]] && psc_stderr "$ws" | grep -q "blocked_reason=$reason"; then
    ok "$label: refused with blocked_reason=$reason"
  else
    fail "$label: expected exit 1 + blocked_reason=$reason (exit $(psc_exit "$ws"))"
    psc_stderr "$ws" | head -5
  fi
  if [[ "$(feed_reason_count "$ws" "$reason")" == "1" ]]; then
    ok "$label: spawn_blocked event with reason $reason reached the agent feed"
  else
    fail "$label: no spawn_blocked feed event with reason $reason"
  fi
  if psc_log "$ws" | grep -q "$reason"; then
    ok "$label: team log was told"
  else
    fail "$label: team log not told"
  fi
}

# ── AC1: clean checkout on the default branch behaves as before ───────────────
echo "--- AC1: clean on main is not refused for the checkout ---"
ws=$(new_repo)
head_before=$(git -C "$ws" rev-parse HEAD)
run_psc_sandboxed "$ws" --role executor --discussion 1
if psc_stderr "$ws" | grep -q "main_checkout"; then
  fail "AC1: clean main was refused"
else
  ok "AC1: clean main passes the checkout check"
fi
[[ "$(git -C "$ws" rev-parse HEAD)" == "$head_before" && "$(git -C "$ws" branch --show-current)" == "main" ]] \
  && ok "AC1: HEAD and branch unchanged" || fail "AC1: HEAD or branch moved"

# ── AC2: dirty on the default branch is left alone (it never was reset) ───────
echo "--- AC2: dirty on main is left alone ---"
ws=$(new_repo)
echo edit >> "$ws/tracked.txt"
run_psc_sandboxed "$ws" --role executor --discussion 1
if psc_stderr "$ws" | grep -q "main_checkout"; then fail "AC2: dirty main was refused"; else ok "AC2: dirty main not refused by this check"; fi
[[ "$(tail -1 "$ws/tracked.txt")" == "edit" ]] && ok "AC2: edit still there" || fail "AC2: edit lost"

# ── AC3: off-branch, clean ────────────────────────────────────────────────────
echo "--- AC3: off the default branch, clean ---"
ws=$(new_repo)
G "$ws" checkout -q -b executor-leak
echo work > "$ws/new.txt"; G "$ws" add new.txt; G "$ws" commit -q -m "local commit"
head_before=$(git -C "$ws" rev-parse HEAD)
main_before=$(git -C "$ws" rev-parse main)
run_psc_sandboxed "$ws" --role executor --discussion 1
assert_refused "$ws" main_checkout_off_default "AC3"
[[ "$(git -C "$ws" branch --show-current)" == "executor-leak" && "$(git -C "$ws" rev-parse HEAD)" == "$head_before" \
   && "$(git -C "$ws" rev-parse main)" == "$main_before" ]] \
  && ok "AC3: branch, HEAD and main untouched" || fail "AC3: branch state changed"
[[ -f "$ws/new.txt" ]] && ok "AC3: committed file still in the tree" || fail "AC3: file gone"

# ── AC4: off-branch with staged work ──────────────────────────────────────────
echo "--- AC4: off the default branch, staged change ---"
ws=$(new_repo)
G "$ws" checkout -q -b executor-leak
echo staged >> "$ws/tracked.txt"; G "$ws" add tracked.txt
echo "brand new" > "$ws/staged-new.txt"; G "$ws" add staged-new.txt
run_psc_sandboxed "$ws" --role executor --discussion 1
assert_refused "$ws" main_checkout_dirty "AC4"
if [[ "$(git -C "$ws" diff --cached --name-only | sort | tr '\n' ' ')" == "staged-new.txt tracked.txt " ]] \
   && [[ "$(tail -1 "$ws/tracked.txt")" == "staged" && -f "$ws/staged-new.txt" ]] \
   && [[ "$(git -C "$ws" branch --show-current)" == "executor-leak" ]]; then
  ok "AC4: staged work and branch preserved"
else
  fail "AC4: staged work or branch lost"
fi

# ── AC5: off-branch with unstaged edit ────────────────────────────────────────
echo "--- AC5: off the default branch, uncommitted edit ---"
ws=$(new_repo)
G "$ws" checkout -q -b executor-leak
echo unstaged >> "$ws/tracked.txt"
run_psc_sandboxed "$ws" --role executor --discussion 1
assert_refused "$ws" main_checkout_dirty "AC5"
[[ "$(tail -1 "$ws/tracked.txt")" == "unstaged" ]] && ok "AC5: uncommitted edit preserved" || fail "AC5: edit lost"

# ── AC6: --dry-run never refuses or touches anything ──────────────────────────
echo "--- AC6: dry-run off-branch ---"
ws=$(new_repo)
G "$ws" checkout -q -b executor-leak
echo unstaged >> "$ws/tracked.txt"
run_psc_sandboxed "$ws" --role executor --discussion 1 --dry-run
if psc_stderr "$ws" | grep -q "main_checkout"; then fail "AC6: dry-run refused"; else ok "AC6: dry-run not refused for the checkout"; fi
[[ "$(tail -1 "$ws/tracked.txt")" == "unstaged" ]] && ok "AC6: edit preserved" || fail "AC6: edit lost"

echo ""
echo "pass=$PASS fail=$FAIL"
[[ "$FAIL" -eq 0 ]]
