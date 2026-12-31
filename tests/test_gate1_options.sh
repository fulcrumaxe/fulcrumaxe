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
unset AUTONOMOUS_TEAM_REPO RUN_PR_TESTS_TREE_ROOT PYTEST_ADDOPTS _BASELINE_DIR RUN_SUITE_POST_FN
mkdir -p "$WORK/state" "$WORK/bin"
# The PR's recorded base is an old commit; the default branch's tip is in $WORK/tip.
cat >"$WORK/bin/gh" <<STUB
#!/bin/sh
case "\$*" in
"api repos/example/discuss/pulls/7"*) echo 7 ;;
"pr view 7 --repo example/code --json baseRefOid,baseRefName"*) printf '%s\tmain\n' 1111111111111111111111111111111111111111 ;;
"repo view example/code --json defaultBranchRef"*) echo main ;;
"api repos/example/code/branches/main"*) cat "$WORK/tip" 2>/dev/null || exit 1 ;;
*) exit 1 ;;
esac
STUB
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

OP="$WORK/operator"
TREE="$WORK/tree"
mkdir -p "$OP/.autonomous-team" "$TREE/tests" "$TREE/fx_engine" "$TREE/.autonomous-team"
cp -r "$REPO_ROOT/scripts" "$OP/scripts"
git init -q --bare -b main "$WORK/oporigin"
git -C "$OP" init -q -b main
git -C "$OP" remote add origin "$WORK/oporigin"

settings() { # <gates json> [<dir>]; the operator's own counts from the default branch
  printf '{"repo": "example/discuss", "code_repo": "example/code", "discussion_repo": "example/discuss", "gates": %s}\n' "$1" \
    >"${2:-$OP}/.autonomous-team/config.json"
  [ $# -gt 1 ] || {
    git -C "$OP" add .autonomous-team/config.json && git -C "$OP" commit -qm settings --allow-empty &&
      git -C "$OP" push -q origin HEAD:main
  }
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
  [ $# -gt 0 ] || set -- --compare-base "$BASE"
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
run "$(git -C "$TREE" rev-parse HEAD)" --compare-base "$BROKEN"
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

# An otherwise green run with a skipped suite is reported as skipped, not pass.
printf '#!/bin/sh\nprintf "%%s " "$@" >>"%s/events"\n' "$WORK" >"$OP/scripts/engine-emit.sh"
printf '{"tests_run": [{"command": "x", "exit_code": null, "skipped": true}]}\n' >"$WORK/skipped.json"
bash -c 'source "$1/lib/gate1-receipt.sh" && gate1_receipt_emit 7 "$2" 0 true "$3"' _ "$OP/scripts" "$BASE" "$WORK/skipped.json"
grep -q -- '--result skipped' "$WORK/events" 2>/dev/null &&
  pass "skip: the gate event says skipped" || fail "skip-event" "$(cat "$WORK/events" 2>/dev/null)"

# A second tree: one failure that is already there, sorted before what a PR adds.
TREE="$WORK/tree2"
mkdir -p "$TREE/tests" "$TREE/fx_engine"
printf '[pytest]\n' >"$TREE/pytest.ini"
printf 'VALUE = 1\n' >"$TREE/fx_engine/mod.py"
printf 'def test_old_failure():\n    assert False\n' >"$TREE/tests/test_a_old.py"
printf 'def test_fine():\n    assert True\n' >"$TREE/tests/test_z.py"
git -C "$TREE" init -q
git -C "$TREE" add pytest.ini fx_engine tests
git -C "$TREE" commit -qm base
BASE="$(git -C "$TREE" rev-parse HEAD)"

commit() { git -C "$TREE" add -A -- pytest.ini fx_engine tests && git -C "$TREE" commit -qm "$1" && git -C "$TREE" rev-parse HEAD; }
only_new() { [ "$RC" -ne 0 ] && [ "$(entry 'e["baseline"]["compared"]["new_failures"]')" = "['tests.test_m::test_new_failure']" ]; }
not_run() { [ "$RC" -ne 0 ] && [ "$(entry 'e["baseline"]["compared"]["reason"], e["baseline"]["compared"]["not_run"]')" = "('incomplete', ['tests.test_z::test_fine'])" ]; }

settings '{"gate1_pytest_baseline": true}'
printf 'VALUE = 1  # same\n' >"$TREE/fx_engine/mod.py"
QUIET="$(git -C "$TREE" commit -qam quiet && git -C "$TREE" rev-parse HEAD)"
run "$QUIET"
[ "$RC" -eq 0 ] && [[ "$(gate_says)" == *"1 known failures, 0 new"* ]] &&
  pass "baseline: the receipt check says what it let through" || fail "known-said" "rc=$RC $(gate_says)"

run "$QUIET" --compare-base "$QUIET"
[ "$RC" -ne 0 ] && [ "$(entry 'e["baseline"]["compared"]["reason"]')" = incomplete ] &&
  pass "baseline: a base that is the head passes nothing" || fail "base-is-head" "rc=$RC $(entry e)"

printf 'import os\n\n\ndef test_env():\n    assert "RUN_SUITE_POST_FN" not in os.environ\n' >"$TREE/tests/test_env.py"
git -C "$TREE" add tests/test_env.py
git -C "$TREE" commit -qm env
run "$(git -C "$TREE" rev-parse HEAD)"
[ "$RC" -eq 0 ] &&
  pass "the runner's verdict function is not in the tests' environment" || fail "post-fn-env" "rc=$RC $(entry e)"
git -C "$TREE" rm -q tests/test_env.py
git -C "$TREE" commit -qm env-gone

printf 'def test_new_failure():\n    assert False\n' >"$TREE/tests/test_m.py"
NEW="$(commit new-failure)"
PYTEST_ADDOPTS="-x --ff" run "$NEW"
only_new && pass "PYTEST_ADDOPTS=-x --ff cannot hide a later failure" || fail "addopts-env" "rc=$RC $(entry e)"

printf '[pytest]\naddopts = --maxfail=1\n' >"$TREE/pytest.ini"
run "$(commit maxfail)"
only_new && pass "--maxfail=1 in the PR's own settings cannot hide one" || fail "maxfail-pr" "rc=$RC $(entry e)"

printf '[pytest]\naddopts = -x\n' >"$TREE/pytest.ini"
commit x-ini >/dev/null
printf 'VALUE = 2\n' >"$TREE/fx_engine/mod.py"
run "$(commit x-pr)" --compare-base "$BASE"
only_new && pass "addopts = -x in pytest.ini cannot hide one" || fail "addopts-ini" "rc=$RC $(entry e)"

git -C "$TREE" rm -q tests/test_m.py
printf '[pytest]\naddopts = -k "not fine"\n' >"$TREE/pytest.ini"
run "$(commit deselect)"
not_run && pass "a passing test the PR deselects makes the run incomplete" || fail "deselect" "rc=$RC $(entry e)"

printf '[pytest]\n' >"$TREE/pytest.ini"
printf 'def pytest_runtest_teardown(item):\n    item.session.shouldfail = "enough"\n' >"$TREE/tests/conftest.py"
run "$(commit stopper)"
not_run && pass "a conftest that stops the run makes it incomplete" || fail "conftest-stop" "rc=$RC $(entry e)"

[[ "$(gate_says)" == *"did not run: tests.test_z::test_fine"* ]] &&
  pass "the receipt check says which test did not run" || fail "not-run-said" "$(gate_says)"
rm "$TREE/tests/conftest.py"
printf '[pytest]\n' >"$TREE/pytest.ini"
printf 'import pytest\n\n\ndef test_fine():\n    assert True\n\n\n@pytest.mark.parametrize("n", [1, 2])\ndef test_each(n):\n    assert n\n\n\nclass TestKept:\n    def test_one(self):\n        pass\n\n    def test_two(self):\n        pass\n' >"$TREE/tests/test_z.py"
git -C "$TREE" add tests/conftest.py tests/test_z.py pytest.ini
git -C "$TREE" commit -qm several
SEVERAL="$(git -C "$TREE" rev-parse HEAD)"
printf 'def test_fine():\n    assert True\n\n\nclass TestKept:\n    def test_one(self):\n        pass\n' >"$TREE/tests/test_z.py"
run "$(commit deleted)" --compare-base "$SEVERAL"
[ "$RC" -eq 0 ] && [ "$(entry 'e["baseline"]["compared"]["removed"]')" = "['tests.test_z.TestKept::test_two', 'tests.test_z::test_each[1]', 'tests.test_z::test_each[2]']" ] &&
  pass "tests deleted from a file that stays are listed and do not block" || fail "deleted" "rc=$RC $(entry e)"
printf 'def test_renamed():\n    assert False\n\n\nclass TestKept:\n    def test_one(self):\n        pass\n' >"$TREE/tests/test_z.py"
run "$(commit renamed)" --compare-base "$SEVERAL"
[ "$RC" -ne 0 ] && [ "$(entry 'e["baseline"]["compared"]["new_failures"]')" = "['tests.test_z::test_renamed']" ] &&
  pass "a renamed test that now fails is a new failure" || fail "renamed" "rc=$RC $(entry e)"
printf 'class Base:\n    def test_two(self):\n        pass\n\n\ndef test_fine():\n    assert True\n\n\nclass TestKept(Base):\n    def test_one(self):\n        pass\n\n    test_two = None\n' >"$TREE/tests/test_z.py"
run "$(commit inherited)" --compare-base "$SEVERAL"
[ "$RC" -ne 0 ] && [ "$(entry 'e["baseline"]["compared"]["not_run"]')" = "['tests.test_z.TestKept::test_two']" ] &&
  pass "a name the class still has, or may inherit, is not removed" || fail "inherited" "rc=$RC $(entry e)"

printf 'import pytest\n\n\ndef test_fine():\n    assert True\n\n\n@pytest.mark.parametrize("n", [1])\ndef test_each(n):\n    assert n\n\n\nclass TestKept:\n    def test_one(self):\n        pass\n\n    def test_two(self):\n        pass\n' >"$TREE/tests/test_z.py"
run "$(commit case-dropped)" --compare-base "$SEVERAL"
[ "$RC" -ne 0 ] && [[ "$(gate_says)" == *"did not run: tests.test_z::test_each[2]"*"dropped on purpose"*"marks=pytest.mark.skip"*"rename the file"* ]] &&
  pass "a dropped parametrize case counts as not run and the message says what to do" || fail "case-dropped" "rc=$RC $(gate_says)"

# A unittest.TestCase base brings no tests, so a method deleted from such a class is removed.
printf 'import unittest\n\n\nclass Unit(unittest.TestCase):\n    def test_one(self):\n        pass\n\n    def test_two(self):\n        pass\n' >"$TREE/tests/test_u.py"
UNIT="$(commit unit)"
printf 'import unittest\n\n\nclass Unit(unittest.TestCase):\n    def test_one(self):\n        pass\n' >"$TREE/tests/test_u.py"
run "$(commit unit-deleted)" --compare-base "$UNIT"
[ "$RC" -eq 0 ] && [[ "$(entry 'e["baseline"]["compared"]["removed"]')" == *"tests.test_u.Unit::test_two"* ]] &&
  pass "a method deleted from a unittest.TestCase class is removed" || fail "unittest" "rc=$RC $(entry e)"
# Anything that may still make the name keeps it counted.
for doubt in decorator keyword twice walrus loop global star; do
  case "$doubt" in
    decorator) printf 'import unittest\n\n\ndef add(c):\n    return c\n\n\n@add\nclass Unit(unittest.TestCase):\n    def test_one(self):\n        pass\n' ;;
    keyword) printf 'import unittest\n\n\nclass Unit(unittest.TestCase, metaclass=type(unittest.TestCase)):\n    def test_one(self):\n        pass\n' ;;
    twice) printf 'import unittest\n\n\nclass Unit(unittest.TestCase):\n    def test_two_hidden(self):\n        pass\n\n\nclass Unit(unittest.TestCase):\n    def test_one(self):\n        pass\n' ;;
    walrus) printf 'import unittest\n\n\nclass Unit(unittest.TestCase):\n    def test_one(self):\n        pass\n\n    if (x := 1):\n        pass\n' ;;
    loop) printf 'import unittest\n\n\nclass Unit(unittest.TestCase):\n    def test_one(self):\n        pass\n\n    for test_x in (None,):\n        pass\n' ;;
    global) printf 'import unittest\n\n\ndef make():\n    global Unit\n\n\nclass Unit(unittest.TestCase):\n    def test_one(self):\n        pass\n' ;;
    star) printf 'import unittest\nfrom os.path import *\n\n\nclass Unit(unittest.TestCase):\n    def test_one(self):\n        pass\n' ;;
  esac >"$TREE/tests/test_u.py"
  run "$(commit "doubt-$doubt")" --compare-base "$UNIT"
  [ "$RC" -ne 0 ] && [[ "$(entry 'e["baseline"]["compared"]["not_run"]')" == *"tests.test_u.Unit::test_two"* ]] &&
    pass "in doubt ($doubt): the deleted method counts as not run" || fail "doubt-$doubt" "rc=$RC $(entry e)"
done
git -C "$TREE" rm -q tests/test_u.py
git -C "$TREE" commit -qm unit-gone

git -C "$TREE" rm -q tests/test_z.py
mkdir -p "$TREE/tests"
run "$(commit removed)"
[ "$RC" -eq 0 ] && pass "a test whose file the PR removed is not missed" || fail "removed-file" "rc=$RC $(entry e)"

# A test that needs a file the tree has but git does not track, and a PR that breaks it.
printf 'def test_local():\n    assert open("local.txt") and "VALUE = 2" in open("fx_engine/mod.py").read()\n' >"$TREE/tests/test_local.py"
LBASE="$(commit needs-local)"
printf 'here\n' >"$TREE/local.txt"
printf 'VALUE = 3\n' >"$TREE/fx_engine/mod.py"
run "$(commit breaks-local)" --compare-base "$LBASE"
[ "$RC" -ne 0 ] && [ "$(entry 'e["baseline"]["compared"]["new_failures"]')" = "['tests.test_local::test_local']" ] &&
  pass "both sides get the untracked files, so the break counts as new" || fail "untracked" "rc=$RC $(entry e)"
LAST="$(git -C "$TREE" rev-parse HEAD)"

settings '{}'
settings '{"gate1_pytest_baseline": true}' "$OP"
run "$LBASE"
[ "$RC" -ne 0 ] && [ "$(entry '"baseline" in e')" = False ] &&
  pass "a setting that is only in the working file is off" || fail "uncommitted-setting" "rc=$RC $(entry e)"
grep -q 'gates.gate1_pytest_baseline does not count' "$WORK/out" &&
  pass "and the run says that it does not count" || fail "uncommitted-said" "$(tail -5 "$WORK/out")"
git -C "$OP" commit -qam not-pushed
run "$LBASE"
[ "$RC" -ne 0 ] && [ "$(entry '"baseline" in e')" = False ] &&
  pass "a setting committed here but not on the default branch is off" || fail "unpushed-setting" "rc=$RC $(entry e)"
settings '{}'

# A time limit ends the run: the copies with the untracked files go with it.
settings '{"gate1_pytest_baseline": true}'
printf 'import time\n\n\ndef test_slow():\n    time.sleep(60)\n' >"$TREE/tests/test_slow.py"
git -C "$TREE" add tests/test_slow.py
git -C "$TREE" commit -qm slow
mkdir -p "$WORK/tmp-term"
TMPDIR="$WORK/tmp-term" RUN_PR_TESTS_TREE_ROOT="$TREE" timeout -s TERM 20 \
  bash "$OP/scripts/run-pr-tests.sh" 7 --manifest-out "$WORK/manifest.json" --compare-base "$BASE" \
  --pr-head-sha "$(git -C "$TREE" rev-parse HEAD)" --changed-files-from "$WORK/changed" >"$WORK/out" 2>&1
RC=$?
LEFT="$(find "$WORK/tmp-term" -name local.txt)"
[ "$RC" -eq 124 ] && grep -q '"partial":true' "$WORK/out" && [ -z "$LEFT" ] &&
  pass "a terminated run leaves no copy behind" || fail "term-cleanup" "rc=$RC $LEFT $(tail -3 "$WORK/out")"
git -C "$TREE" rm -q tests/test_slow.py
git -C "$TREE" commit -qm slow-gone
settings '{}'

mkdir -p "$WORK/keep"
_BASELINE_DIR="$WORK/keep" RUN_SUITE_POST_FN=true run "$LAST"
[ "$RC" -ne 0 ] && [ -d "$WORK/keep" ] &&
  pass "the environment cannot name a folder to delete or a verdict function" ||
  fail "env-names" "rc=$RC folder=$(ls -d "$WORK/keep" 2>/dev/null)"

# Through gate1-invoke.sh with no --pr-base-sha, after the default branch moved
# on: the recorded base is not its tip, so the project gate's base is dropped and
# the comparison takes the merge base of the head and that branch.
printf '#!/bin/sh\necho gate1_containment_verdict=UNCONTAINED\n' >"$OP/scripts/gate1-verify-containment.sh"
settings '{"gate1_pytest_baseline": true}'
UP="$WORK/up"
TREE="$WORK/tree3"
git init -q -b main "$UP"
mkdir -p "$UP/tests" "$UP/fx_engine"
printf '[pytest]\n' >"$UP/pytest.ini"
printf 'VALUE = 1\n' >"$UP/fx_engine/mod.py"
printf 'def test_old_failure():\n    assert False\n' >"$UP/tests/test_a_old.py"
git -C "$UP" add pytest.ini fx_engine tests
git -C "$UP" commit -qm base
git clone -q "$UP" "$TREE"
printf 'VALUE = 2\n' >"$TREE/fx_engine/mod.py"
PR_HEAD="$(commit change)"
printf 'other\n' >"$UP/fx_engine/other.py"
git -C "$UP" add fx_engine/other.py
git -C "$UP" commit -qm moved-on
git -C "$UP" rev-parse HEAD >"$WORK/tip"

through_invoke() { # <head> [<more flags>...]; sets RC, RECEIPT
  local head="$1"
  shift
  rm -f "$WORK/receipt-path"
  bash "$OP/scripts/gate1-invoke.sh" --pr 7 --tree "$TREE" --pr-head-sha "$head" \
    --changed-files-from "$WORK/changed" --receipt-path-out "$WORK/receipt-path" "$@" >"$WORK/out" 2>&1
  RC=$?
  RECEIPT="$(cat "$WORK/receipt-path" 2>/dev/null || true)"
}
compared() { # <python expression over c>
  python3 -I -c 'import json, sys
c = json.load(open(sys.argv[1]))["head_reported"]["tests_run"][0]["baseline"]["compared"]
print(eval(sys.argv[2]))' "$RECEIPT" "$1" 2>/dev/null
}

through_invoke "$PR_HEAD"
[ "$RC" -eq 0 ] && [ "$(compared 'c["pr_failing"], c["new_failures_count"]')" = "(1, 0)" ] &&
  pass "main moved on: gate1-invoke still compares with the merge base" || fail "moved-main" "rc=$RC $(tail -8 "$WORK/out")"
printf 'def test_new_failure():\n    assert False\n' >"$TREE/tests/test_m.py"
through_invoke "$(commit new-failure)"
[ "$RC" -ne 0 ] && [ "$(compared 'c["new_failures"]')" = "['tests.test_m::test_new_failure']" ] &&
  pass "main moved on: a new failure still fails" || fail "moved-main-new" "rc=$RC $(tail -8 "$WORK/out")"
EARLIER="$(git -C "$TREE" rev-parse HEAD)"
printf 'VALUE = 3\n' >"$TREE/fx_engine/mod.py"
through_invoke "$(commit later)" --pr-base-sha "$EARLIER"
[ "$RC" -ne 0 ] && [ "$(compared 'c["new_failures"]')" = "['tests.test_m::test_new_failure']" ] &&
  pass "an earlier commit of the PR as --pr-base-sha does not make its failure known" ||
  fail "earlier-base" "rc=$RC $(tail -8 "$WORK/out")"

# The tui sweep reads the run's own file list, not another pull request's.
printf 'fx_engine/mod.py\n' >"$WORK/swept"
SAID="$(bash "$OP/scripts/hooks/pre-merge.d/tui-tester-sweep.sh" --pr 7 --changed-files "$WORK/swept" 2>&1)"
SWEEP_RC=$?
[ "$SWEEP_RC" -eq 0 ] && [[ "$SAID" == *"does not touch dashboard_tui"* ]] &&
  pass "the tui sweep takes the runner's file list" || fail "sweep-list" "rc=$SWEEP_RC $SAID"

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
