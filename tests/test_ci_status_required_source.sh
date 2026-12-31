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
jqx=""; prev=""
for a in "$@"; do [ "$prev" = "--jq" ] && jqx="$a"; prev="$a"; done
# Apply the caller's own --jq to each JSON page, as `gh api --paginate --jq` does.
pages() {
  local any=0 f
  for f in "$STUB/$1".*; do
    [ -f "$f" ] || continue
    any=1
    jq -r "$jqx" "$f" || exit 1
  done
  [ "$any" = 1 ] || printf '%s' "$2" | jq -r "$jqx"
}
case "$args" in
  *"actions/variables/CI_DISABLED"*) echo "HTTP/2.0 404 Not Found"; exit 1 ;;
  "pr view"*"headRefOid"*) echo "abc123"; exit 0 ;;
  "pr view"*"baseRefName"*) cat "$STUB/base.txt" 2>/dev/null || echo "main"; exit 0 ;;
  "pr view"*changedFiles*)
    cat "$STUB/changed_files.txt" 2>/dev/null || echo 1; exit 0 ;;
  *"/pulls/"*"/files"*)
    [ -f "$STUB/pr_files_fail" ] && exit 1
    pages files '[{"filename":"src/a.py","status":"modified"}]'; exit 0 ;;
  *"/actions/runs?head_sha="*)
    [ -f "$STUB/runs_fail" ] && exit 1
    pages runs '{"total_count":1,"workflow_runs":[{"status":"completed"}]}'; exit 0 ;;
  *"/protection/required_status_checks"*)
    [ -f "$STUB/protection.txt" ] || exit 1
    cat "$STUB/protection.txt"; exit 0 ;;
  *"/rules/branches/"*)
    [ -f "$STUB/rules.txt" ] || exit 1
    cat "$STUB/rules.txt"; exit 0 ;;
  *"/actions/workflows"*)
    [ -f "$STUB/workflows.txt" ] || exit 1
    cat "$STUB/workflows.txt"; exit 0 ;;
  *"/contents/.github/workflows/fulcrumaxe-ci.yml"*)
    printf '%s\n' "$args" > "$STUB/contents_args"
    [ -f "$STUB/generated_unreadable" ] && { echo "gh: Server Error (HTTP 500)" >&2; exit 1; }
    [ -f "$STUB/generated_ci" ] && { echo ".github/workflows/fulcrumaxe-ci.yml"; exit 0; }
    echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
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

# set_files <changed_files> <page-json>...   /   set_runs <page-json>...
set_files() { rm -f "$STUB"/files.*; echo "$1" > "$STUB/changed_files.txt"; shift; local i=1 pg; for pg in "$@"; do printf '%s' "$pg" > "$STUB/files.$i"; i=$((i + 1)); done; }
set_runs()  { rm -f "$STUB"/runs.*; local i=1 pg; for pg in "$@"; do printf '%s' "$pg" > "$STUB/runs.$i"; i=$((i + 1)); done; }
DONE2='{"total_count":2,"workflow_runs":[{"status":"completed"},{"status":"completed"}]}'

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

echo "=== the project names its own checks (ci.required_checks) ==="
reset_stub
printf '{"ci": {"required_checks": ["check"]}}' > "$CI_STATUS_CONFIG_FILE"
printf '[%s,%s]' "$(gha check success)" "$(gha extra failure)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "config: source" "$(field "$OUT" SOURCE)" "config"
expect_eq "config: required set = the named checks" "$(field "$OUT" SET)" "check"
expect_eq "config: named check green => pass" "$(field "$OUT" RC)" "0"
OUT="$(run fulcrumaxe/fulcrumaxe)"
expect_eq "config: stands in for the engine list too" "$(field "$OUT" SET)" "check"
printf 'check\nlint\n' > "$STUB/protection.txt"
OUT="$(run acme/widgets)"
expect_eq "config: protected contexts are added, not dropped" "$(field "$OUT" SET)" "check,lint"
expect_eq "config: a protected context that is absent blocks" "$(field "$OUT" RC)" "1"
rm -f "$STUB/protection.txt"
printf '[%s]' "$(gha extra success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "config: a named check that did not run blocks" "$(field "$OUT" RC)" "1"
printf '[%s]' "$(gha check success)" > "$STUB/check_runs.json"
printf '[{"filename":".github/workflows/ci.yml","status":"modified"}]' > "$STUB/files.1"
expect_eq "config, no protection: a workflow edit cannot pass on its own checks" "$(field "$(run acme/widgets)" RC)" "1"
printf 'check\n' > "$STUB/protection.txt"
expect_eq "config with protection: a workflow edit is judged by the checks" "$(field "$(run acme/widgets)" RC)" "0"
rm -f "$STUB/protection.txt" "$STUB/files.1"
for value in '[]' '"check"' '["check", 3]' 'null'; do
  printf '{"ci": {"required_checks": %s}}' "$value" > "$CI_STATUS_CONFIG_FILE"
  OUT="$(run acme/widgets)"
  expect_eq "config: required_checks=$value fails closed" "$(field "$OUT" RC)" "1"
  expect_contains "config: required_checks=$value is named" "$(field "$OUT" REASON)" "ci.required_checks"
done
printf '{broken' > "$CI_STATUS_CONFIG_FILE"
expect_eq "config: unreadable config fails closed" "$(field "$(run acme/widgets)" RC)" "1"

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
set_runs '{"total_count":2,"workflow_runs":[{"status":"completed"},{"status":"in_progress"}]}'
OUT="$(run acme/widgets)"
expect_eq "race: unregistered job behind an unfinished run -> not a pass" "$(field "$OUT" RC)" "1"
expect_eq "race: pending state" "$(field "$OUT" STATE)" "pending"
expect_contains "race: reason names the unfinished run" "$(field "$OUT" REASON)" "have not completed"
set_runs '{"total_count":1,"workflow_runs":[{"status":"queued"}]}'
printf '[%s,%s]' "$(gha lint success)" '{"name":"test","status":"queued","conclusion":null,"app":{"slug":"github-actions"},"html_url":""}' > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "queued run -> pending" "$(field "$OUT" STATE)" "pending"
# paginated: page 1 all completed, an in-progress run only on page 2
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
set_runs '{"total_count":2,"workflow_runs":[{"status":"completed"}]}' '{"total_count":2,"workflow_runs":[{"status":"queued"}]}'
OUT="$(run acme/widgets)"
expect_eq "in-progress run on a later page -> pending" "$(field "$OUT" STATE)" "pending"
# page 2 never delivered: listed < total_count -> fail closed
set_runs '{"total_count":2,"workflow_runs":[{"status":"completed"}]}'
OUT="$(run acme/widgets)"
expect_eq "run list shorter than total_count: fail closed" "$(field "$OUT" STATE)" "fail"
expect_contains "run list shorter than total_count: says incomplete" "$(field "$OUT" REASON)" "incomplete"
set_runs "$DONE2"
OUT="$(run acme/widgets)"
expect_eq "all runs completed, lint green -> passes" "$(field "$OUT" RC)" "0"
touch "$STUB/runs_fail"
OUT="$(run acme/widgets)"
expect_eq "unreadable workflow runs: fail closed" "$(field "$OUT" STATE)" "fail"
rm -f "$STUB/runs_fail"

echo "=== ran mode: a PR that edits workflows fails closed ==="
reset_stub
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
set_files 1 '[{"filename":".github/workflows/ci.yml","status":"modified"}]'
OUT="$(run acme/widgets)"
expect_eq "workflow file changed: blocked" "$(field "$OUT" RC)" "1"
expect_eq "workflow file changed: fail state" "$(field "$OUT" STATE)" "fail"
expect_contains "workflow file changed: tells the boss how to proceed" "$(field "$OUT" REASON)" "Add branch protection"
expect_contains "workflow file changed: says a person can merge it" "$(field "$OUT" REASON)" "have a person read the change and merge it on GitHub"
set_files 1 '[{"filename":".github/workflows/test.yml","status":"removed"}]'
OUT="$(run acme/widgets)"
expect_eq "workflow file deleted: blocked" "$(field "$OUT" STATE)" "fail"
# rename OUT of .github/workflows/: only previous_filename shows it
set_files 1 '[{"filename":"ci-off/test.yml","previous_filename":".github/workflows/test.yml","status":"renamed"}]'
OUT="$(run acme/widgets)"
expect_eq "workflow renamed out of .github/workflows/: blocked" "$(field "$OUT" STATE)" "fail"
expect_contains "workflow renamed out: names the workflow rule" "$(field "$OUT" REASON)" "edits CI workflows"
set_files 2 '[{"filename":"src/a.py","status":"modified"}]' '[{"filename":"ci-off/t.yml","previous_filename":".github/workflows/t.yml","status":"renamed"}]'
OUT="$(run acme/widgets)"
expect_eq "workflow rename on page 2: blocked" "$(field "$OUT" STATE)" "fail"
# probe J: the new name carries 0x1f (used to shift previous_filename into the status field)
set_files 1 '[{"filename":"X\u001fY","previous_filename":".github/workflows/t.yml","status":"renamed"}]'
OUT="$(run acme/widgets)"
expect_eq "probe J: 0x1f in renamed filename, rename out: blocked" "$(field "$OUT" STATE)" "fail"
expect_contains "probe J: it is the workflow rule that fires" "$(field "$OUT" REASON)" "edits CI workflows"
set_files 1 '[{"filename":"a\tb.yml","previous_filename":".github/workflows/t.yml","status":"renamed"}]'
OUT="$(run acme/widgets)"
expect_eq "tab in renamed filename, rename out: blocked" "$(field "$OUT" STATE)" "fail"
# rename with no previous path
set_files 1 '[{"filename":"ci-off/test.yml","status":"renamed"}]'
OUT="$(run acme/widgets)"
expect_eq "rename with no previous_filename: fail closed" "$(field "$OUT" STATE)" "fail"
# probe K: truncation masked by newline-bearing names (3 changed, 2 listed)
set_files 3 '[{"filename":"a\nb","status":"added"},{"filename":"c","status":"added"}]'
OUT="$(run acme/widgets)"
expect_eq "probe K: newline names do not inflate the count; short list fails closed" "$(field "$OUT" STATE)" "fail"
expect_contains "probe K: says the list is incomplete" "$(field "$OUT" REASON)" "incomplete"
# the same newline names with an honest count pass
set_files 2 '[{"filename":"a\nb","status":"added"},{"filename":"c","status":"added"}]'
OUT="$(run acme/widgets)"
expect_eq "newline names with a complete list: ordinary PR passes" "$(field "$OUT" RC)" "0"
# listing shorter than changed_files (REST cap)
set_files 3000 '[{"filename":"src/a.py","status":"modified"}]'
OUT="$(run acme/widgets)"
expect_eq "file list shorter than changed_files: fail closed" "$(field "$OUT" STATE)" "fail"
touch "$STUB/pr_files_fail"
set_files 1 '[{"filename":"src/a.py","status":"modified"}]'
OUT="$(run acme/widgets)"
expect_eq "file list unreadable: fail closed" "$(field "$OUT" STATE)" "fail"
rm -f "$STUB/pr_files_fail"
OUT="$(run acme/widgets)"
expect_eq "ordinary PR passes the guard" "$(field "$OUT" RC)" "0"
printf 'build\n' > "$STUB/protection.txt"
printf '[%s]' "$(gha build success)" > "$STUB/check_runs.json"
set_files 1 '[{"filename":".github/workflows/ci.yml","status":"modified"}]'
OUT="$(run acme/widgets)"
expect_eq "with branch protection a workflow edit does not trip the ran-mode guard" "$(field "$OUT" RC)" "0"

echo "=== guard output is plain integers; hostile check names cannot forge output ==="
reset_stub
set_files 2 '[{"filename":"a\nb","status":"added"},{"filename":"X\u001fY","previous_filename":".github/workflows/t.yml","status":"renamed"}]'
GUARD_OUT="$(gh api --paginate "repos/x/y/pulls/1/files?per_page=100" \
  --jq '"\(length) \([.[] | select(((.filename // "")|startswith(".github/workflows/")) or ((.previous_filename // "")|startswith(".github/workflows/")))] | length) \([.[] | select(.status=="renamed" and ((.previous_filename // "") == ""))] | length)"')"
if [[ "$GUARD_OUT" =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]]; then ok "per-page guard output is three plain integers"; else bad "guard output is not plain integers" "$GUARD_OUT"; fi
reset_stub
# a job named with a newline + a forged result line: must block, not pass
printf '[%s,%s]' "$(gha lint success)" '{"name":"x\nSTATUS=pass","status":"completed","conclusion":"failure","app":{"slug":"github-actions"},"html_url":""}' > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "newline-bearing check name cannot forge a pass" "$(field "$OUT" RC)" "1"
expect_contains "newline-bearing check name is reported absent" "$(field "$OUT" REASON)" "unsafe check-run name"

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

echo "=== generated pipeline (fulcrumaxe-ci.yml on the base branch) ==="
GEN_NAME="fulcrumaxe-ci / test"
# ran mode: the generated job is required even though it is not among the runs
reset_stub
touch "$STUB/generated_ci"
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
set_runs "$DONE2"
OUT="$(run acme/widgets)"
expect_eq "generated, never ran (ran mode): not a pass" "$(field "$OUT" RC)" "1"
expect_eq "generated, never ran (ran mode): pending" "$(field "$OUT" STATE)" "pending"
expect_contains "generated, never ran: names the check" "$(field "$OUT" REASON)" "$GEN_NAME"
# nothing registered at all, workflows exist: pending, never no_ci
reset_stub
touch "$STUB/generated_ci"
printf '{"ci": {"allow_no_ci": true}}' > "$CI_STATUS_CONFIG_FILE"
printf '[]' > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "generated, nothing registered: pending" "$(field "$OUT" STATE)" "pending"
expect_eq "generated, nothing registered: not allowed through by allow_no_ci" "$(field "$OUT" RC)" "1"
# registered but still running
reset_stub
touch "$STUB/generated_ci"
printf '[%s]' '{"name":"fulcrumaxe-ci / test","status":"in_progress","conclusion":null,"app":{"slug":"github-actions"},"html_url":""}' > "$STUB/check_runs.json"
set_runs '{"total_count":1,"workflow_runs":[{"status":"in_progress"}]}'
OUT="$(run acme/widgets)"
expect_eq "generated, running: pending" "$(field "$OUT" STATE)" "pending"
# failing
printf '[%s]' "$(gha "$GEN_NAME" failure)" > "$STUB/check_runs.json"
set_runs "$DONE2"
OUT="$(run acme/widgets)"
expect_eq "generated, failing: fail" "$(field "$OUT" STATE)" "fail"
expect_contains "generated, failing: names it" "$(field "$OUT" REASON)" "$GEN_NAME"
# green
printf '[%s]' "$(gha "$GEN_NAME" success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "generated, green: passes" "$(field "$OUT" RC)" "0"
expect_contains "generated, green: in the required set" "$(field "$OUT" SET)" "$GEN_NAME"
# protection mode: required contexts plus the generated job
reset_stub
touch "$STUB/generated_ci"
printf 'build\n' > "$STUB/protection.txt"
printf '[%s]' "$(gha build success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "generated + protection, generated missing: pending" "$(field "$OUT" STATE)" "pending"
printf '[%s,%s]' "$(gha build success)" "$(gha "$GEN_NAME" success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "generated + protection, both green: passes" "$(field "$OUT" RC)" "0"
expect_eq "generated + protection: set has both" "$(field "$OUT" SET | tr ',' '\n' | sort | tr '\n' ',')" "build,$GEN_NAME,"
printf '[%s,%s]' "$(gha build success)" "$(gha "$GEN_NAME" failure)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "generated + protection, generated red: fail" "$(field "$OUT" STATE)" "fail"
# a PR that edits workflows cannot rewrite the generated job
set_files 1 '[{"filename":".github/workflows/fulcrumaxe-ci.yml","status":"modified"}]'
printf '[%s,%s]' "$(gha build success)" "$(gha "$GEN_NAME" success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "generated: a PR editing workflows fails closed" "$(field "$OUT" RC)" "1"
# unreadable base file: fail closed
reset_stub
touch "$STUB/generated_unreadable"
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "generated file unreadable: fail closed" "$(field "$OUT" STATE)" "fail"
# absent file: behaviour unchanged (ran mode, no extra name)
reset_stub
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "no generated file: set is only what ran" "$(field "$OUT" SET)" "lint"
# the engine repo never reads it
reset_stub
touch "$STUB/generated_ci"
OUT="$(run fulcrumaxe/fulcrumaxe)"
expect_eq "engine repo: set is still the hardcoded array" "$(field "$OUT" SOURCE)" "engine"

# ── non-default and stacked bases, retarget, title-only edit ──
reset_stub
touch "$STUB/generated_ci"
echo "release/2.x" > "$STUB/base.txt"
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
set_runs "$DONE2"
OUT="$(run acme/widgets)"
expect_eq "non-default base with the file: generated check still required (pending)" "$(field "$OUT" STATE)" "pending"
expect_contains "non-default base: the ref is URL-encoded" "$(cat "$STUB/contents_args")" "ref=release%2F2.x"
printf '[%s]' "$(gha "$GEN_NAME" success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "non-default base, job ran green: passes" "$(field "$OUT" RC)" "0"
echo "fx/pr-41-stack" > "$STUB/base.txt"
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "stacked PR (base is another PR's branch): job never ran -> pending" "$(field "$OUT" STATE)" "pending"
expect_contains "stacked PR: pending reason names the generated check" "$(field "$OUT" REASON)" "$GEN_NAME"
printf '[%s]' "$(gha "$GEN_NAME" failure)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "stacked PR: red generated check fails" "$(field "$OUT" STATE)" "fail"
printf '[%s]' "$(gha "$GEN_NAME" success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "stacked PR: green passes" "$(field "$OUT" RC)" "0"
# a base without the file (no generated pipeline there) is not held to it
rm -f "$STUB/generated_ci"
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "base without the file: nothing extra required" "$(field "$OUT" SET)" "lint"
rm -f "$STUB/base.txt"
# retarget: `edited` with changes.base runs the job, which reports on the head
reset_stub
touch "$STUB/generated_ci"
printf '[%s]' "$(gha "$GEN_NAME" success)" > "$STUB/check_runs.json"
set_runs "$DONE2"
OUT="$(run acme/widgets)"
expect_eq "retarget: the job's result for the head is read" "$(field "$OUT" RC)" "0"
# title-only edit: the job is skipped by its own if:. A skipped run never
# supersedes the real result for the same head...
GEN_RUN() { printf '{"name":"fulcrumaxe-ci / test","status":"completed","conclusion":"%s","app":{"slug":"github-actions"},"html_url":"","check_suite":{"id":%s}}' "$1" "$2"; }
printf '[%s,%s]' "$(GEN_RUN success 100)" "$(GEN_RUN skipped 200)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "title-only edit after a green run: still green" "$(field "$OUT" RC)" "0"
printf '[%s,%s]' "$(GEN_RUN failure 100)" "$(GEN_RUN skipped 200)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "title-only edit after a red run: still red" "$(field "$OUT" STATE)" "fail"
# ...but a head whose only run was skipped has not been tested
printf '[%s]' "$(GEN_RUN skipped 200)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "only a skipped run: did not run, blocked" "$(field "$OUT" STATE)" "skipped"
# other required names keep the strict skipped rule
reset_stub
printf 'build\n' > "$STUB/protection.txt"
touch "$STUB/generated_ci"
printf '[%s,%s,%s]' "$(gha "$GEN_NAME" success)" "$(gha build skipped)" "$(gha build success)" > "$STUB/check_runs.json"
OUT="$(run acme/widgets)"
expect_eq "other names: a skipped duplicate still blocks" "$(field "$OUT" RC)" "1"
# ── operator-facing reasons ──
reset_stub
touch "$STUB/generated_ci"
printf 'build\n' > "$STUB/protection.txt"
printf '[%s,%s]' "$(gha build success)" "$(gha "$GEN_NAME" success)" > "$STUB/check_runs.json"
set_files 1 '[{"filename":".github/workflows/fulcrumaxe-ci.yml","status":"modified"}]'
OUT="$(run acme/widgets)"
expect_eq "workflow edit with the generated file on base: refused" "$(field "$OUT" RC)" "1"
expect_contains "refusal states the true reason" "$(field "$OUT" REASON)" "base has the engine's generated CI workflow; a PR that edits workflows has to be read and merged by a person on GitHub"
reset_stub
touch "$STUB/generated_ci"
printf '[%s]' "$(gha lint success)" > "$STUB/check_runs.json"
set_runs "$DONE2"
OUT="$(run acme/widgets --wait)"
expect_contains "wait timeout: says it timed out" "$(field "$OUT" REASON)" "CI wait timed out"
expect_contains "wait timeout: Actions disabled" "$(field "$OUT" REASON)" "GitHub Actions is disabled"
expect_contains "wait timeout: out of minutes" "$(field "$OUT" REASON)" "out of Actions minutes"
expect_contains "wait timeout: workflow file missing on the head" "$(field "$OUT" REASON)" "missing on the PR head"

echo "=== the list of engine repositories ==="
reset_stub
printf 'build\n' > "$STUB/protection.txt"
OUT="$(run fulcrumaxe/fulcrumaxe-x)"
expect_eq "a similar name is not the engine" "$(field "$OUT" SOURCE)" "protection"
HALF="$WORK/half"; mkdir -p "$HALF"; cp "$(dirname "$CI_LIB")"/*.sh "$HALF/"
load_half() { ( export FX_ENGINE_REPOS=from-the-environment; source "$HALF/ci-status-check.sh" 2>&1; echo "RC:$? REASON:${CI_STATUS_FAIL_REASON:-}" ); }
: > "$HALF/engine-identity.sh"
expect_contains "empty file: refused" "$(load_half)" "RC:1 REASON:scripts/lib/engine-identity.sh is missing or names no repository"
printf 'FX_ENGINE_REPOS=()\n' > "$HALF/engine-identity.sh"
expect_contains "list with no entry: refused" "$(load_half)" "half installed"
mv "$HALF/engine-identity.sh" "$HALF/engine-identity.moved"
expect_contains "missing file: refused, and says to update" "$(load_half)" "Run the update again."

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
