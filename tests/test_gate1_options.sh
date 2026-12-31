#!/usr/bin/env bash
# tests/test_gate1_options.sh
#
# gates.gate1_pytest_baseline, gates.gate1_skip_engine_python_suites and
# gate1-invoke.sh --plane. A copy of scripts/ stands in for the operator's
# checkout, a small repository for the PR's tree. No network, no real gh.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1 -- $2"; FAIL=$((FAIL + 1)); }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export AUTONOMOUS_TEAM_STATE_DIR="$WORK/state" PYTHONDONTWRITEBYTECODE=1
export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=true SSH_ASKPASS=
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset AUTONOMOUS_TEAM_REPO RUN_PR_TESTS_TREE_ROOT
mkdir -p "$WORK/state" "$WORK/bin"
printf '#!/bin/sh\n[ "$1 $2" = "api repos/example/discuss/pulls/7" ] && { echo 7; exit 0; }\nexit 1\n' >"$WORK/bin/gh"
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

OP="$WORK/operator"
TREE="$WORK/tree"
mkdir -p "$OP/.autonomous-team" "$TREE/tests" "$TREE/fx_engine" "$TREE/.autonomous-team"
cp -r "$REPO_ROOT/scripts" "$OP/scripts"
git -C "$OP" init -q

settings() { # <gates json> [<dir>]
  printf '{"repo": "example/discuss", "code_repo": "example/code", "discussion_repo": "example/discuss", "gates": %s}\n' "$1" \
    >"${2:-$OP}/.autonomous-team/config.json"
}

# The tree: one test that fails already, and a module the PR changes.
printf '[pytest]\n' >"$TREE/pytest.ini"
printf 'VALUE = 1\n' >"$TREE/fx_engine/mod.py"
printf 'def test_old_failure():\n    assert False\n' >"$TREE/tests/test_old.py"
git -C "$TREE" init -q
git -C "$TREE" add pytest.ini fx_engine tests
git -C "$TREE" commit -qm base
BASE="$(git -C "$TREE" rev-parse HEAD)"
printf 'VALUE = 2\n' >"$TREE/fx_engine/mod.py"
git -C "$TREE" commit -qam harmless
HARMLESS="$(git -C "$TREE" rev-parse HEAD)"
printf 'fx_engine/mod.py\n' >"$WORK/changed"

run() { # <head sha> [<base flag>...]; sets RC, leaves $WORK/manifest.json
  local head="$1"
  shift
  [ $# -gt 0 ] || set -- --pr-base-sha "$BASE"
  rm -f "$WORK/manifest.json"
  RUN_PR_TESTS_TREE_ROOT="$TREE" bash "$OP/scripts/run-pr-tests.sh" 7 --manifest-out "$WORK/manifest.json" \
    --pr-head-sha "$head" --changed-files-from "$WORK/changed" "$@" >"$WORK/out" 2>&1
  RC=$?
}

entry() { # <python expression over e, the tree-wide pytest entry>
  python3 -I -c 'import json, sys
e = next(t for t in json.load(open(sys.argv[1]))["tests_run"] if "pytest" in t["command"])
print(eval(sys.argv[2]))' "$WORK/manifest.json" "$1" 2>/dev/null
}

gate_says() { # the receipt check's reading of the last run's manifest
  local receipt
  receipt="$(python3 -I -c 'import json, sys
print(json.dumps({"head_reported": {"partial": False, **json.load(open(sys.argv[1]))}}))' "$WORK/manifest.json")"
  bash -c 'source "$1/lib/gate1-receipt-check.sh" && _g1rc_test_results "$2"' _ "$OP/scripts" "$receipt" 2>&1
}

settings '{}'
run "$HARMLESS"
[ "$RC" -ne 0 ] && [ "$(entry '"baseline" in e')" = False ] &&
  pass "with no setting a known failure still fails the run" ||
  fail "no-setting" "rc=$RC $(tail -5 "$WORK/out")"

settings '{"gate1_pytest_baseline": "true"}'
run "$HARMLESS"
[ "$RC" -ne 0 ] && pass "a setting that is not exactly true is off" || fail "string-true" "rc=$RC"

settings '{}'
settings '{"gate1_pytest_baseline": true, "gate1_skip_engine_python_suites": true}' "$TREE"
run "$HARMLESS"
[ "$RC" -ne 0 ] && [ "$(entry 'e["exit_code"]')" = 1 ] &&
  pass "the tree under test cannot switch either setting on" ||
  fail "tree-settings" "rc=$RC $(entry e)"

settings '{"gate1_pytest_baseline": true}'
run "$HARMLESS"
[ "$RC" -eq 0 ] && [ "$(entry 'e["exit_code"]')" = 0 ] &&
  [ "$(entry 'e["baseline"]["compared"]["new_failures_count"]')" = 0 ] && gate_says >/dev/null &&
  pass "baseline: only known failures is a pass, and the receipt check takes it" ||
  fail "baseline-known" "rc=$RC $(entry e) $(tail -5 "$WORK/out")"

run "$HARMLESS" --no-pr-base
[ "$RC" -ne 0 ] && [ "$(entry 'e["baseline"]["compared"]["reason"]')" = incomplete ] &&
  pass "baseline: no base is incomplete, not a pass" || fail "baseline-no-base" "rc=$RC $(entry e)"

printf 'def test_new_failure():\n    assert False\n' >"$TREE/tests/test_new.py"
git -C "$TREE" add tests/test_new.py
git -C "$TREE" commit -qm new-failure
run "$(git -C "$TREE" rev-parse HEAD)"
[ "$RC" -ne 0 ] && [ "$(entry 'e["baseline"]["compared"]["new_failures"]')" = "['tests.test_new::test_new_failure']" ] &&
  pass "baseline: a new failing id fails and is named" || fail "baseline-new" "rc=$RC $(entry e)"

# A base whose run does not finish: its tests cannot even be collected.
git -C "$TREE" rm -q tests/test_new.py
printf 'import not_there\n' >"$TREE/tests/test_broken.py"
git -C "$TREE" add tests/test_broken.py
git -C "$TREE" commit -qm broken-base
BROKEN="$(git -C "$TREE" rev-parse HEAD)"
printf 'def test_fine():\n    assert True\n' >"$TREE/tests/test_broken.py"
git -C "$TREE" commit -qam mend
run "$(git -C "$TREE" rev-parse HEAD)" --pr-base-sha "$BROKEN"
[ "$RC" -ne 0 ] && [ "$(entry 'e["baseline"]["compared"]["of"]')" = base ] &&
  pass "baseline: a base run that crashes is incomplete, not a pass" || fail "baseline-crash" "rc=$RC $(entry e)"

settings '{"gate1_skip_engine_python_suites": true}'
run "$(git -C "$TREE" rev-parse HEAD)"
[ "$(entry 'e["skipped"], e["exit_code"]')" = "(True, None)" ] &&
  ! grep -q 'test_old_failure' "$WORK/out" &&
  pass "skip: the suite is not run and is recorded as skipped" || fail "skip-recorded" "rc=$RC $(entry e)"
SAID="$(gate_says)"
GATE_RC=$?
[ "$GATE_RC" -ne 0 ] && [[ "$SAID" == *skipped* ]] &&
  pass "skip: the receipt check does not take it as a pass" || fail "skip-not-pass" "rc=$GATE_RC $SAID"

# --plane: which repository the PR is on, by role and never by name.
cat >"$OP/scripts/run-pr-tests.sh" <<'STUB'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
  [ "$1" != --manifest-out ] || echo '{"routing":[],"tests_run":[],"partial":false,"measured_tree":{}}' >"$2"
  shift
done
STUB
printf '#!/bin/sh\necho gate1_containment_verdict=UNCONTAINED\n' >"$OP/scripts/gate1-verify-containment.sh"
settings '{}'
invoke() {
  rm -f "$WORK/receipt-path"
  bash "$OP/scripts/gate1-invoke.sh" --pr 7 --tree "$TREE" --pr-head-sha "$BASE" --pr-base-sha "$BASE" \
    --changed-files-from "$WORK/changed" --receipt-path-out "$WORK/receipt-path" "$@" >"$WORK/out" 2>&1
  RC=$?
  RECEIPT="$(cat "$WORK/receipt-path" 2>/dev/null || true)"
}

invoke
[ "$RC" -eq 0 ] && [[ "$RECEIPT" == *example*code* ]] &&
  pass "no --plane keys the receipt to the code repository" || fail "plane-default" "rc=$RC $RECEIPT"
invoke --plane discussion
[ "$RC" -eq 0 ] && [[ "$RECEIPT" == *example*discuss* ]] &&
  pass "--plane discussion keys the receipt to the discussion repository" || fail "plane-discussion" "rc=$RC $RECEIPT $(tail -3 "$WORK/out")"
invoke --plane other/repo
[ "$RC" -ne 0 ] && [ -z "$RECEIPT" ] && pass "--plane takes no repository name" || fail "plane-name" "rc=$RC $RECEIPT"

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
