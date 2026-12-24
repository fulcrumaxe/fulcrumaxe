#!/usr/bin/env bash
# tests/test_bash_without_compgen.sh: what removes tokens and keys, and what
# ignores GATE1_RECEIPT_*, also works on a bash without the completion builtin.
# The builtin is replaced by a function that returns 127, which every child bash
# inherits. All values are made up.
set -uo pipefail

ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home" "$WORK/state" "$WORK/bin" "$WORK/nolist"
export HOME="$WORK/home" AUTONOMOUS_TEAM_STATE_DIR="$WORK/state" AUTONOMOUS_TEAM_REPO="test/repo"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
unset STEP5_TEST_MODE

SHA="abcdef0123456789abcdef0123456789abcdef01"
printf '#!/bin/sh\ncase "$*" in *headRefOid*) echo %s ;; *body*) echo "Gate 1: PASS" ;; esac\n' "$SHA" >"$WORK/bin/gh"
for tool in claude tmux systemctl crontab; do printf '#!/bin/sh\nexit 97\n' >"$WORK/bin/$tool"; done
# A python3 that cannot list the environment, and is the real one otherwise.
printf '#!/bin/sh\ncase "$*" in *"join(os.environ)"*) exit 1 ;; esac\nexec %s "$@"\n' "$(command -v python3)" >"$WORK/nolist/python3"
chmod +x "$WORK"/bin/* "$WORK"/nolist/python3
export PATH="$WORK/bin:$PATH" CLAUDE_BIN=/bin/false

compgen() { return 127; }
export -f compgen
bash -c 'compgen -b' >/dev/null 2>&1
[[ $? -eq 127 ]] && pass "a child bash has no working builtin" || fail "the builtin still works in a child bash"

# ── 1: the project's test command gets no token ──────────────────────────────
P="$WORK/proj"
mkdir -p "$P/scripts/lib" "$P/.autonomous-team"
cp "$ENGINE/scripts/run-pr-tests.sh" "$P/scripts/"
for lib in repo-resolve.sh pr-base-derive.sh worktree-ground-check.sh project_test_command.py; do
  cp "$ENGINE/scripts/lib/$lib" "$P/scripts/lib/"
done
printf '{"layout": 1}' >"$P/.autonomous-team/engine-install.json"
printf '%s' '{"tests":{"command":["sh","-c","echo \"${MY_TOKEN-unset}|${GH_TOKEN-unset}|${GITHUB_TOKEN-unset}|${KEEP_ME-unset}\" > env.txt"]}}' \
  >"$P/.autonomous-team/config.json"
git -C "$P" init -q && git -C "$P" add -A && git -C "$P" commit -qm base
head_sha="$(git -C "$P" rev-parse HEAD)"
echo x.txt >"$WORK/files.txt"
run_tests() { # [extra PATH entry]
  rm -f "$P/env.txt"
  (cd "$P" && PATH="${1:+$1:}$PATH" MY_TOKEN=made-up-1 GH_TOKEN=made-up-2 GITHUB_TOKEN=made-up-3 KEEP_ME=kept \
    FLAKY_HISTORY_PATH="$WORK/flaky.jsonl" RUN_PR_TESTS_PROJECT_TIMEOUT=60 \
    bash scripts/run-pr-tests.sh 1 --pr-head-sha "$head_sha" --changed-files-from "$WORK/files.txt" --pr-base-sha "$head_sha") \
    >"$WORK/run.log" 2>&1
}
run_tests
rc=$?
if [[ $rc -eq 0 && "$(cat "$P/env.txt" 2>/dev/null)" == "unset|unset|unset|kept" ]]; then
  pass "the test command sees no token and keeps the rest"
else
  fail "rc=$rc env='$(cat "$P/env.txt" 2>/dev/null)' $(tail -5 "$WORK/run.log")"
fi
run_tests "$WORK/nolist"
rc=$?
if [[ $rc -ne 0 && ! -e "$P/env.txt" ]] && grep -q 'cannot list the environment' "$WORK/run.log"; then
  pass "no list of names: the tests are not run"
else
  fail "no list of names: rc=$rc $(tail -5 "$WORK/run.log")"
fi

# ── 2: a GATE1_RECEIPT_* value in the environment does not stand in ──────────
source "$ENGINE/tests/lib/gate1-receipt-fixture.sh"
gate1_test_env 77 test/repo
printf '{"tests":{"command":["true"]}}' >"$P/.autonomous-team/config.json"
receipt() { # <STEP5_TEST_MODE> <shell code after sourcing the check>
  env "${GATE1_TEST_ENV[@]}" STEP5_TEST_MODE="$1" bash -c 'source "$0"; eval "$1"' \
    "$ENGINE/scripts/lib/gate1-receipt-check.sh" "$2" 2>&1
}
check='gate1_receipt_check 77 test/repo; echo "rc=$?"'
loop="gate1_loop_refuses 77 test/repo '$P'; echo \"rc=\$?\""
[[ "$(receipt 1 "$check")" == *rc=0* ]] && pass "in test mode the stand-in result is read" || fail "test mode: $(receipt 1 "$check")"
[[ "$(receipt "" "$check")" == *rc=1* ]] && pass "outside test mode the merge wrapper's check does not take it" || fail "wrapper check: $(receipt "" "$check")"
# The loop's answer is the other way round: 0 refuses.
[[ "$(receipt "" "$loop")" == *rc=0* ]] && pass "outside test mode the loop does not take it" || fail "loop: $(receipt "" "$loop")"

# ── 3: a started agent gets no key and no token ──────────────────────────────
spawn_env() { # [extra PATH entry]
  PATH="${1:+$1:}$PATH" ANTHROPIC_API_KEY=made-up-4 SOME_API_KEY=made-up-5 MY_TOKEN=made-up-6 KEEP_ME=kept \
    bash "$ENGINE/scripts/spawn-agent.sh" --role executor --dry-run-env-dump 2>"$WORK/spawn.err"
}
out="$(spawn_env)"
rc=$?
if [[ $rc -eq 0 ]] && grep -q '^KEEP_ME=kept$' <<<"$out" && ! grep -qE '^(ANTHROPIC_API_KEY|SOME_API_KEY|MY_TOKEN)=' <<<"$out"; then
  pass "keys and tokens are gone, the rest stays"
else
  fail "spawn rc=$rc left: $(grep -cE 'made-up' <<<"$out") made-up value(s); $(tail -3 "$WORK/spawn.err")"
fi
out="$(spawn_env "$WORK/nolist")"
rc=$?
if [[ $rc -ne 0 ]] && ! grep -q 'made-up' <<<"$out" && grep -q 'cannot list the environment' "$WORK/spawn.err"; then
  pass "no list of names: nothing is spawned"
else
  fail "spawn without a list: rc=$rc $(tail -3 "$WORK/spawn.err")"
fi

# ── the guard ────────────────────────────────────────────────────────────────
guard="$ENGINE/scripts/ci/no-compgen-names-guard.py"
out="$(python3 -I "$guard" 2>&1)" && pass "guard: nothing in the tree lists names that way" || fail "guard: $out"
mkdir -p "$WORK/tree/scripts" "$WORK/tree/hooks" "$WORK/tree/loop-bootstrap"
for form in '-e' '-v PREFIX_' '-A variable'; do
  printf 'for v in $(comp%s %s); do :; done\n' gen "$form" >"$WORK/tree/scripts/x.sh"
  python3 -I "$guard" "$WORK/tree" >/dev/null 2>&1 && fail "guard misses $form" || pass "guard: turns red on $form"
done

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
