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

# ── 1: the project's test command gets no key and no token ───────────────────
P="$WORK/proj"
mkdir -p "$P/scripts/lib" "$P/.autonomous-team"
cp "$ENGINE/scripts/run-pr-tests.sh" "$P/scripts/"
for lib in repo-resolve.sh pr-base-derive.sh worktree-ground-check.sh project_test_command.py; do
  cp "$ENGINE/scripts/lib/$lib" "$P/scripts/lib/"
done
printf '{"layout": 1}' >"$P/.autonomous-team/engine-install.json"
SECRETS=(MY_TOKEN GH_TOKEN GITHUB_TOKEN CLAUDE_CODE_OAUTH_TOKEN SOME_API_KEY APP_SECRET APP_SECRET_KEY APP_ACCESS_KEY
  APP_PASSWORD APP_PAT SIGNING_KEY VITE_OPENAI_API_KEY PGPASSWORD DATABASE_URL APP_DATABASE_URL ANTHROPIC_ORG OPENAI_ORG
  AWS_ACCESS_KEY_ID GH_HOST SSH_AUTH_SOCK ENV
  REDIS_URL POSTGRES_URL MONGODB_URI MYSQL_URL DATABASE_URL_UNPOOLED SENTRY_DSN db_passwd APP_CREDENTIALS npm_token)
# Removed for what they hold, whatever they are called.
BY_VALUE=(QUEUE_ADDR PROXY_BASE_URL)
HARMLESS=(KEEP_ME NEXT_PUBLIC_MAP_KEY VITE_ANYTHING STRIPE_PUBLISHABLE_KEY SUPABASE_ANON_KEY CACHE_KEY AWS_REGION
  ANTHROPIC_BASE_URL GH_REPO)
config() { # <extra tests keys>
  printf '{"tests":{"command":["sh","-c","env > env.txt; test ! -e fail-me"]%s}}' "$1" >"$P/.autonomous-team/config.json"
}
git -C "$P" init -q
config ',"keep_env":["TEST_DB_PASSWORD"]'
git -C "$P" add -A && git -C "$P" commit -qm base
base_sha="$(git -C "$P" rev-parse HEAD)"
echo x.txt >"$WORK/files.txt"
run_tests() { # [extra PATH entry]
  rm -f "$P/env.txt" "$P/leak-py.txt"
  git -C "$P" add -A && git -C "$P" commit -qm head --allow-empty
  (
    cd "$P" || exit 1
    for name in "${SECRETS[@]}" "${HARMLESS[@]}"; do export "$name=made-up-$name"; done
    export TEST_DB_PASSWORD=made-up-kept
    for name in "${BY_VALUE[@]}"; do export "$name=amqp://someone:made-up-$name@host.invalid/x"; done
    PATH="${1:+$1:}$PATH" FLAKY_HISTORY_PATH="$WORK/flaky.jsonl" RUN_PR_TESTS_PROJECT_TIMEOUT=60 \
      env 'a-b_TOKEN=made-up-odd' bash scripts/run-pr-tests.sh 1 --pr-head-sha "$(git rev-parse HEAD)" \
      --changed-files-from "$WORK/files.txt" --pr-base-sha "$base_sha"
  ) >"$WORK/run.log" 2>&1
}
seen() { # <file>: the secrets it still holds
  local name
  for name in "${SECRETS[@]}" a-b_TOKEN; do grep -q "^$name=made-up" "$1" 2>/dev/null && printf '%s ' "$name"; done
  for name in "${BY_VALUE[@]}"; do grep -q "^$name=" "$1" 2>/dev/null && printf '%s ' "$name"; done
}
# A json.py in the tree must not be imported by the runner itself.
printf 'raise SystemExit(41)\n' >"$P/json.py"
run_tests
rc=$?
missing=""
for name in "${HARMLESS[@]}"; do grep -q "^$name=made-up" "$P/env.txt" 2>/dev/null || missing+="$name "; done
if [[ $rc -eq 0 && -e "$P/env.txt" && -z "$(seen "$P/env.txt")" && -z "$missing" ]]; then
  pass "the test command sees no key and no token, and keeps the harmless ones"
else
  fail "rc=$rc left: $(seen "$P/env.txt") missing: $missing $(tail -5 "$WORK/run.log")"
fi
if grep -q '^TEST_DB_PASSWORD=made-up-kept$' "$P/env.txt" 2>/dev/null \
    && grep -q 'keep_env.*TEST_DB_PASSWORD' "$WORK/run.log" && grep -q 'removed from the environment.*MY_TOKEN' "$WORK/run.log" \
    && ! grep -q 'made-up' "$WORK/run.log"; then
  pass "a name on the base's keep_env list stays; kept and removed names are printed, no values"
else
  fail "names: $(grep -E 'keep_env|removed' "$WORK/run.log")"
fi
: >"$P/fail-me"
run_tests
rc=$?
if [[ $rc -ne 0 ]] && grep -q 'These variables were removed.*tests.keep_env' "$WORK/run.log"; then
  pass "a failed test run says which names were removed and what to do"
else
  fail "failed run: rc=$rc $(tail -3 "$WORK/run.log")"
fi
rm "$P/fail-me" "$P/json.py"

# A pull request that only adds engine tests runs the engine's suites: no keys there either.
mkdir -p "$P/fx_engine/tests"
printf 'import os\n\n\ndef test_x():\n    open("leak-py.txt", "w").write("".join(f"{k}={v}\\n" for k, v in os.environ.items()))\n' \
  >"$P/fx_engine/tests/test_leak_x.py"
echo fx_engine/tests/test_leak_x.py >"$WORK/files.txt"
run_tests
rc=$?
if [[ $rc -eq 0 && -e "$P/leak-py.txt" && -z "$(seen "$P/leak-py.txt")" ]]; then
  pass "engine suites get no key and no token"
else
  fail "engine suites: rc=$rc left: $(seen "$P/leak-py.txt") $(tail -5 "$WORK/run.log")"
fi
if grep -q '^GH_CONFIG_DIR=.*gh-empty' "$P/leak-py.txt" 2>/dev/null; then
  pass "and no real gh folder"
else
  fail "the suites got the real gh folder"
fi
rm -f "$P/leak-py.txt"
# The pull request removes the stamp: that changes its own gate, so none of its code runs.
rm "$P/.autonomous-team/engine-install.json"
run_tests
rc=$?
if [[ $rc -ne 0 && ! -e "$P/leak-py.txt" ]] && grep -q 'the install stamp.*no suite is run' "$WORK/run.log"; then
  pass "a pull request that removes the stamp runs no suite at all"
else
  fail "stamp removed by the pull request: rc=$rc ran=$([[ -e "$P/leak-py.txt" ]] && echo yes || echo no) $(tail -5 "$WORK/run.log")"
fi
# A base without the stamp, a pull request that adds it: not an installed project.
installed_base="$base_sha"
git -C "$P" add -A && git -C "$P" commit -qm "no stamp" --allow-empty
base_sha="$(git -C "$P" rev-parse HEAD)"
printf '{"layout": 1}' >"$P/.autonomous-team/engine-install.json"
run_tests
if [[ -e "$P/leak-py.txt" && -z "$(seen "$P/leak-py.txt")" ]] && ! grep -q '^GH_CONFIG_DIR=.*gh-empty' "$P/leak-py.txt"; then
  pass "a stamp that only the pull request has does not count"
else
  fail "stamp added by the pull request: $(tail -5 "$WORK/run.log")"
fi
base_sha="$installed_base"

# A pull request that asks to keep a token: nothing runs, a person has to merge it.
echo x.txt >"$WORK/files.txt"
config ',"keep_env":["TEST_DB_PASSWORD","MY_TOKEN"]'
run_tests
rc=$?
if [[ $rc -ne 0 && ! -e "$P/env.txt" ]] && grep -q 'changes its own test command (tests.keep_env)' "$WORK/run.log"; then
  pass "a pull request that changes keep_env needs a person"
else
  fail "keep_env change: rc=$rc $(tail -5 "$WORK/run.log")"
fi
config ',"keep_env":["TEST_DB_PASSWORD"]'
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
[[ "$(receipt "" "$check")" == *rc=1* ]] && pass "outside test mode the check itself does not take it" || fail "check: $(receipt "" "$check")"
# The loop's answer is the other way round: 0 refuses.
[[ "$(receipt "" "$loop")" == *rc=0* ]] && pass "outside test mode the loop does not take it" || fail "loop: $(receipt "" "$loop")"

body() { # <STEP5_TEST_MODE>
  env STEP5_TEST_MODE="$1" TWO_GATE_PR_BODY_77='Gate 1: PASS\nGate 2: PASS' "${GATE1_TEST_ENV[@]}" bash -c \
    'source "$0"; check_two_gate_markers 77 test/repo; echo "rc=$? $TWO_GATE_FAIL_REASON"' "$ENGINE/scripts/lib/two-gate-check.sh" 2>&1
}
# The gh stand-in's body has no Gate 2 line.
[[ "$(body 1)" == *rc=0* ]] && pass "in test mode the stand-in PR text is read" || fail "two-gate test mode: $(body 1)"
[[ "$(body "")" == *rc=1*"Gate 2"* ]] && pass "outside test mode the PR's own text is read" || fail "two-gate: $(body "")"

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
