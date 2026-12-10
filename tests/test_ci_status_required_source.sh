#!/usr/bin/env bash
# tests/test_ci_status_required_source.sh — where check_ci_status gets its
# required check set (bug 75: customer repos were held to the engine's own CI).
#
# Run: bash tests/test_ci_status_required_source.sh
#
# `gh` is a stub on PATH driven by files in $STUB (no network). Cases:
#   engine repo            -> the engine's hardcoded set, unchanged
#   customer + protection  -> the branch-protection contexts
#   customer + ruleset     -> the ruleset contexts
#   customer, no protection, checks ran -> the checks that ran
#   customer, no workflows -> fast "no CI" result; opt-in off (rc 1) and on (rc 3)

set -uo pipefail
export FX_FORBID_MODEL_CALLS=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CI_LIB="$REPO_ROOT/scripts/lib/ci-status-check.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUB="$WORK/stub"
mkdir -p "$STUB" "$WORK/bin"
export STUB
export CI_STATUS_TEST_MODE=1
export CI_STATUS_TEST_AUDIT_FILE="$WORK/audit.jsonl"
export CI_STATUS_CONFIG_FILE="$WORK/config.json"
export CI_POLL_INTERVAL=1
export CI_MAX_WAIT_SECONDS=1

cat > "$WORK/bin/gh" <<'GHEOF'
#!/usr/bin/env bash
# Stub gh. Reads canned answers from $STUB; a missing file means "403/404".
args="$*"
case "$args" in
  *"actions/variables/CI_DISABLED"*) echo "HTTP/2.0 404 Not Found"; exit 1 ;;
  "pr view"*"headRefOid"*) echo "abc123"; exit 0 ;;
  "pr view"*"baseRefName"*) echo "main"; exit 0 ;;
  "pr view"*changedFiles*)
    cat "$STUB/changed_files.txt" 2>/dev/null || echo 1; exit 0 ;;
  *"/pulls/"*"/files"*)
    [ -f "$STUB/pr_files_fail" ] && exit 1
    # Already in the post-jq shape: filename, previous_filename, status joined by US (0x1f)
    cat "$STUB/pr_files.tsv" 2>/dev/null || printf 'src/a.py\037\037modified\n'; exit 0 ;;
  *"/actions/runs?head_sha="*)
    [ -f "$STUB/runs_fail" ] && exit 1
    # Already in the post-jq shape: T<total_count> then one S<status> per run
    cat "$STUB/runs.txt" 2>/dev/null || printf 'T1\nScompleted\n'; exit 0 ;;
  *"/protection/required_status_checks"*)
    [ -f "$STUB/protection.txt" ] || exit 1
    cat "$STUB/protection.txt"; exit 0 ;;
  *"/rules/branches/"*)
    [ -f "$STUB/rules.txt" ] || exit 1
    cat "$STUB/rules.txt"; exit 0 ;;
  *"/actions/workflows"*)
    [ -f "$STUB/workflows.txt" ] || exit 1
    cat "$STUB/workflows.txt"; exit 0 ;;
  *"/check-runs"*)
    cat "$STUB/check_runs.json" 2>/dev/null || echo "[]"; exit 0 ;;
esac
echo "gh stub: unhandled: $args" >&2
exit 1
GHEOF
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

PASS=0; FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; FAIL=$((FAIL + 1)); }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$3', got '$2'"; fi; }
expect_contains() { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1" "missing '$3' in: $2"; fi; }

gha() { printf '{"name":"%s","status":"completed","conclusion":"%s","app":{"slug":"github-actions"},"html_url":""}' "$1" "$2"; }

reset_stub() {
  rm -f "$STUB"/*
  rm -f "$CI_STATUS_CONFIG_FILE"
}

# run <repo> [--wait]  -> prints RC/STATE/REASON/SOURCE/SET lines; stderr merged
run() {
  local repo="$1"; shift
  (
    source "$CI_LIB"
    check_ci_status 1 "$repo" "$@" 2>"$WORK/stderr"
    rc=$?
    echo "RC:$rc"
    echo "STATE:${CI_STATUS_STATE:-}"
    echo "REASON:${CI_STATUS_FAIL_REASON:-}"
    echo "SOURCE:${CI_REQUIRED_SOURCE:-}"
    echo "SET:$(IFS=,; echo "${CI_REQUIRED_SET[*]:-}")"
    echo "STDERR:$(tr '\n' ' ' < "$WORK/stderr")"
  )
}
field() { printf '%s\n' "$1" | sed -n "s/^$2://p" | head -1; }

echo "=== engine repo: the same required set as before ==="
reset_stub
# Only 'tui' ran and passed: the engine's other nine required names are absent.
printf '[%s]' "$(gha tui success)" > "$STUB/check_runs.json"
OUT="$(run fulcrumaxe/fulcrumaxe)"
expect_eq "engine: source is engine" "$(field "$OUT" SOURCE)" "engine"
expect_eq "engine: blocked, other required names absent" "$(field "$OUT" RC)" "1"
expect_contains "engine: names 'ts-backend' as absent" "$(field "$OUT" REASON)" "ts-backend"
expect_contains "engine: names 'install-layouts (both layouts)' as absent" "$(field "$OUT" REASON)" "install-layouts (both layouts)"
expect_eq "engine: required set is exactly the hardcoded array" "$(field "$OUT" SET)" \
  "$( (source "$CI_LIB"; IFS=,; echo "${CI_REQUIRED_CHECKS[*]}") )"
OUT="$(run Fulcrumaxe/Fulcrumaxe)"
expect_eq "engine: slug match is case-insensitive" "$(field "$OUT" SOURCE)" "engine"
OUT="$(run autonomous-agent-7/fulcrumaxe)"
expect_eq "engine: private engine repo also uses the engine set" "$(field "$OUT" SOURCE)" "engine"

echo "=== customer repo with branch protection ==="
reset_stub
printf 'build\nlint\n' > "$STUB/protection.txt"
printf '[%s,%s,%s]' "$(gha build success)" "$(gha lint success)" "$(gha extra failure)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "protection: source" "$(field "$OUT" SOURCE)" "protection"
expect_eq "protection: required set = protected contexts" "$(field "$OUT" SET)" "build,lint"
expect_eq "protection: unrequired red check does not block" "$(field "$OUT" RC)" "0"
printf '[%s]' "$(gha build success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "protection: missing required context blocks" "$(field "$OUT" RC)" "1"
expect_contains "protection: names the absent context" "$(field "$OUT" REASON)" "lint"
rm -f "$STUB/protection.txt"
printf 'ruleset-check\n' > "$STUB/rules.txt"
printf '[%s]' "$(gha ruleset-check success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "ruleset: source" "$(field "$OUT" SOURCE)" "protection"
expect_eq "ruleset: required set = ruleset contexts" "$(field "$OUT" SET)" "ruleset-check"
expect_eq "ruleset: green passes" "$(field "$OUT" RC)" "0"

echo "=== customer repo, no protection, checks ran ==="
reset_stub
printf '[%s,%s]' "$(gha test success)" "$(gha lint success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "ran: source" "$(field "$OUT" SOURCE)" "ran"
expect_eq "ran: required set = checks that ran" "$(field "$OUT" SET | tr ',' '\n' | sort | tr '\n' ',')" "lint,test,"
expect_eq "ran: all green passes, engine names not demanded" "$(field "$OUT" RC)" "0"
# Skipped job is NOT dropped from the set (SEC-2): lint green, test skipped.
printf '[%s,%s]' "$(gha lint success)" "$(gha test skipped)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "ran: skipped job is not passing" "$(field "$OUT" RC)" "1"
expect_eq "ran: skipped job -> skipped state" "$(field "$OUT" STATE)" "skipped"
expect_contains "ran: skipped job named" "$(field "$OUT" REASON)" "test"
printf '[%s,%s]' "$(gha test success)" "$(gha lint failure)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "ran: a red check blocks" "$(field "$OUT" RC)" "1"
expect_contains "ran: names the red check" "$(field "$OUT" REASON)" "lint"

echo "=== ran mode: not-yet-registered and in-flight work is pending ==="
reset_stub
# lint done green, 'test' (needs: lint) not registered yet, but its workflow run is still going.
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
printf 'T2\nScompleted\nSin_progress\n' > "$STUB/runs.txt"
OUT="$(run acme/widgets)"
expect_eq "race: unregistered job behind an unfinished run -> not a pass" "$(field "$OUT" RC)" "1"
expect_eq "race: pending state" "$(field "$OUT" STATE)" "pending"
expect_contains "race: reason names the unfinished run" "$(field "$OUT" REASON)" "have not completed"
printf 'T1\nSqueued\n' > "$STUB/runs.txt"
printf '[%s,%s]' "$(gha lint success)" '{"name":"test","status":"queued","conclusion":null,"app":{"slug":"github-actions"},"html_url":""}' > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "queued run -> pending" "$(field "$OUT" STATE)" "pending"
# paginated: earlier pages all completed, an in-progress run only on a later page
printf 'T3\nScompleted\nScompleted\nSin_progress\n' > "$STUB/runs.txt"
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "in-progress run on a later page -> pending" "$(field "$OUT" STATE)" "pending"
# listed fewer runs than total_count -> fail closed
printf 'T250\nScompleted\nScompleted\n' > "$STUB/runs.txt"
OUT="$(run acme/widgets)"
expect_eq "run list shorter than total_count: fail closed" "$(field "$OUT" STATE)" "fail"
expect_contains "run list shorter than total_count: says incomplete" "$(field "$OUT" REASON)" "incomplete"
printf 'T2\nScompleted\nScompleted\n' > "$STUB/runs.txt"
OUT="$(run acme/widgets)"
expect_eq "all runs completed, lint green -> passes" "$(field "$OUT" RC)" "0"
touch "$STUB/runs_fail"
OUT="$(run acme/widgets)"
expect_eq "unreadable workflow runs: fail closed" "$(field "$OUT" STATE)" "fail"
rm -f "$STUB/runs_fail"

echo "=== ran mode: a PR that edits workflows fails closed ==="
reset_stub
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
printf '.github/workflows/ci.yml\037\037modified\n' > "$STUB/pr_files.tsv"
OUT="$(run acme/widgets)"
expect_eq "workflow file changed: blocked" "$(field "$OUT" RC)" "1"
expect_eq "workflow file changed: fail state" "$(field "$OUT" STATE)" "fail"
expect_contains "workflow file changed: tells the boss how to proceed" "$(field "$OUT" REASON)" "--force-no-ci"
expect_contains "workflow file changed: mentions branch protection" "$(field "$OUT" REASON)" "add branch protection"
printf '.github/workflows/test.yml\037\037removed\n' > "$STUB/pr_files.tsv"
OUT="$(run acme/widgets)"
expect_eq "workflow file deleted: blocked" "$(field "$OUT" STATE)" "fail"
# rename OUT of .github/workflows/: only previous_filename shows it
printf 'ci-off/test.yml\037.github/workflows/test.yml\037renamed\n' > "$STUB/pr_files.tsv"
OUT="$(run acme/widgets)"
expect_eq "workflow renamed out of .github/workflows/: blocked" "$(field "$OUT" STATE)" "fail"
expect_contains "workflow renamed out: names the workflow rule" "$(field "$OUT" REASON)" "edits CI workflows"
# rename with an unreadable previous path
printf 'ci-off/test.yml\037\037renamed\n' > "$STUB/pr_files.tsv"
OUT="$(run acme/widgets)"
expect_eq "rename with no previous_filename: fail closed" "$(field "$OUT" STATE)" "fail"
# listing shorter than changed_files (REST cap / truncation)
printf 'src/a.py\037\037modified\n' > "$STUB/pr_files.tsv"
echo 3000 > "$STUB/changed_files.txt"
OUT="$(run acme/widgets)"
expect_eq "file list shorter than changed_files: fail closed" "$(field "$OUT" STATE)" "fail"
echo 1 > "$STUB/changed_files.txt"
touch "$STUB/pr_files_fail"
OUT="$(run acme/widgets)"
expect_eq "file list unreadable: fail closed" "$(field "$OUT" STATE)" "fail"
rm -f "$STUB/pr_files_fail"
OUT="$(run acme/widgets)"
expect_eq "ordinary PR passes the guard" "$(field "$OUT" RC)" "0"
printf 'build\n' > "$STUB/protection.txt"
printf '[%s]' "$(gha build success)" > "$STUB/check_runs.json"
printf '.github/workflows/ci.yml\037\037modified\n' > "$STUB/pr_files.tsv"
OUT="$(run acme/widgets)"
expect_eq "with branch protection a workflow edit does not trip the ran-mode guard" "$(field "$OUT" RC)" "0"

echo "=== customer repo with no workflows ==="
reset_stub
echo 0 > "$STUB/workflows.txt"
printf '[]' > "$STUB/check_runs.json"
START=$SECONDS
OUT="$(run acme/widgets --wait)"
ELAPSED=$((SECONDS - START))
expect_eq "no CI, opt-in off: blocked" "$(field "$OUT" RC)" "1"
expect_eq "no CI, opt-in off: distinct state" "$(field "$OUT" STATE)" "no_ci"
expect_contains "no CI, opt-in off: message says how to proceed" "$(field "$OUT" REASON)" "ci.allow_no_ci"
expect_contains "no CI, opt-in off: logged" "$(field "$OUT" STDERR)" "NO CI CONFIGURED"
[ "$ELAPSED" -le 3 ] && ok "no CI: fast (${ELAPSED}s, no wait)" || bad "no CI: took ${ELAPSED}s"
printf '{"ci": {"allow_no_ci": false}}' > "$CI_STATUS_CONFIG_FILE"
OUT="$(run acme/widgets --wait)"
expect_eq "no CI, key explicitly false: blocked" "$(field "$OUT" RC)" "1"
printf '{"ci": {"allow_no_ci": "true"}}' > "$CI_STATUS_CONFIG_FILE"
OUT="$(run acme/widgets --wait)"
expect_eq "no CI, key is a string not boolean true: blocked" "$(field "$OUT" RC)" "1"
printf '{"ci": {"allow_no_ci": true}}' > "$CI_STATUS_CONFIG_FILE"
START=$SECONDS
OUT="$(run acme/widgets --wait)"
ELAPSED=$((SECONDS - START))
expect_eq "no CI, opt-in on: proceeds with rc 3" "$(field "$OUT" RC)" "3"
expect_eq "no CI, opt-in on: still the distinct state" "$(field "$OUT" STATE)" "no_ci"
expect_contains "no CI, opt-in on: logged" "$(field "$OUT" STDERR)" "no CI signal"
[ "$ELAPSED" -le 3 ] && ok "no CI opt-in: fast (${ELAPSED}s)" || bad "no CI opt-in: took ${ELAPSED}s"

echo "=== workflows exist but nothing registered yet: pending, not no-CI ==="
reset_stub
echo 2 > "$STUB/workflows.txt"
printf '[]' > "$STUB/check_runs.json"
printf '{"ci": {"allow_no_ci": true}}' > "$CI_STATUS_CONFIG_FILE"
OUT="$(run acme/widgets)"
expect_eq "workflows present: not treated as no CI" "$(field "$OUT" RC)" "1"
expect_eq "workflows present: pending" "$(field "$OUT" STATE)" "pending"

echo "=== workflow list unreadable: fail closed ==="
reset_stub
printf '[]' > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "unreadable workflows: blocked" "$(field "$OUT" RC)" "1"
expect_eq "unreadable workflows: fail state" "$(field "$OUT" STATE)" "fail"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
