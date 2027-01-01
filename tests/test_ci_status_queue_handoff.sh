#!/usr/bin/env bash
# tests/test_ci_status_queue_handoff.sh — what check_ci_status asks for when the
# merge is handed to a queue: the project's own list, and of the ruleset's other
# contexts only that none is red or cancelled.
#
# Run: bash tests/test_ci_status_queue_handoff.sh
#
# A throwaway project holds a copy of scripts/lib; `gh` is a stub on PATH.

set -uo pipefail
export FX_FORBID_MODEL_CALLS=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUB="$WORK/stub"; PROJ="$WORK/proj"
mkdir -p "$STUB" "$WORK/bin" "$PROJ/scripts" "$PROJ/.autonomous-team"
cp -R "$REPO_ROOT/scripts/lib" "$PROJ/scripts/lib"
export STUB
export CI_STATUS_TEST_MODE=1
export CI_STATUS_TEST_AUDIT_FILE="$WORK/audit.jsonl"
export CI_POLL_INTERVAL=1 CI_MAX_WAIT_SECONDS=1
unset CI_STATUS_CONFIG_FILE

cat > "$WORK/bin/gh" <<'GHEOF'
#!/usr/bin/env bash
args="$*"
jqx=""; prev=""
for a in "$@"; do [ "$prev" = "--jq" ] && jqx="$a"; prev="$a"; done
answer() { [ -f "$STUB/$1" ] || exit 1; if [ -n "$jqx" ]; then jq -cr "$jqx" "$STUB/$1"; else cat "$STUB/$1"; fi; }
case "$args" in
  *"actions/variables/CI_DISABLED"*) echo "HTTP/2.0 404 Not Found"; exit 1 ;;
  "pr view"*"headRefOid"*) echo "abc123" ;;
  "pr view"*"baseRefName"*) echo "main" ;;
  *"/contents/.github/workflows/fulcrumaxe-ci.yml"*)
    [ -f "$STUB/generated" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    echo ".github/workflows/fulcrumaxe-ci.yml" ;;
  *"/pulls/7/files"*) answer files.json ;;
  "pr view"*"changedFiles"*) echo 1 ;;
  *"/protection/required_status_checks"*)
    [ ! -f "$STUB/protection.fail" ] || { echo "gh: Server Error (HTTP $(cat "$STUB/protection.fail"))" >&2; exit 1; }
    [ -f "$STUB/protection.json" ] || { echo "gh: Branch not protected (HTTP 404)" >&2; exit 1; }
    answer protection.json ;;
  *"/rules/branches/"*) answer rules.json ;;
  *"/branches/main --jq"*) answer branch.json ;;
  *"/commits/abc123/check-runs"*) answer runs.json ;;
  *"/commits/abc123/statuses"*) answer statuses.json ;;
  *) echo "gh stub: unhandled: $args" >&2; exit 1 ;;
esac
GHEOF
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

PASS=0; FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; FAIL=$((FAIL + 1)); }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$3', got '$2'"; fi; }
expect_contains() { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1" "missing '$3' in: $2"; fi; }

git -C "$PROJ" init -q
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
config() { printf '{"ci":{"required_checks":[%s]}}\n' "$1" > "$PROJ/.autonomous-team/config.json"; }
commit_as_main() {
  git -C "$PROJ" add -A && git -C "$PROJ" commit -q --allow-empty -m c &&
    git -C "$PROJ" update-ref refs/remotes/origin/main HEAD
}
run_json() { printf '{"name":"%s","status":"%s","conclusion":%s,"app":{"slug":"%s"},"html_url":""}' "$1" "$2" "$3" "${4:-github-actions}"; }
runs() { local IFS=,; printf '{"check_runs":[%s]}\n' "$*" > "$STUB/runs.json"; }
rules() { # rules <merge_queue 0|1> <context...>
  local q="$1" c list=""; shift
  for c in "$@"; do list="$list,{\"context\":\"$c\"}"; done
  [ "$q" = 1 ] && q='{"type":"merge_queue"},' || q=""
  printf '[%s{"type":"required_status_checks","parameters":{"required_status_checks":[%s]}}]\n' "$q" "${list#,}" > "$STUB/rules.json"
}
reset() {
  rm -f "$STUB"/*
  config '"check"'; commit_as_main
  rules 1 check e2e fx-gate1
  runs "$(run_json check completed '"success"')"
  echo '[]' > "$STUB/statuses.json"
  branch off
}
branch() { # branch <enforcement_level> <context...>: what GET branches/main says of classic protection
  local level="$1" c list=""; shift
  for c in "$@"; do list="$list,\"$c\""; done
  printf '{"protection":{"required_status_checks":{"enforcement_level":"%s","contexts":[%s],"checks":[]}}}\n' "$level" "${list#,}" > "$STUB/branch.json"
}
gate() { # gate <handoff 0|1> -> OUT="rc state", ERR
  OUT="$(env HANDOFF="$1" bash -c 'source "$1/scripts/lib/ci-status-check.sh"
    [ "$HANDOFF" != 1 ] || CI_STATUS_QUEUE_HANDOFF=1
    rc=0; check_ci_status 7 acme/app || rc=$?
    echo "$rc $CI_STATUS_STATE"; echo "$CI_STATUS_FAIL_REASON" >&2' _ "$PROJ" 2>"$WORK/err")"
  ERR="$(cat "$WORK/err")"
}

echo "-- handed to a queue: the project's list, the rest left and named"
reset; gate 1
expect_eq "passes with the queue's contexts absent" "$OUT" "0 pass"
expect_contains "each is named" "$ERR" "left to GitHub's queue: e2e, fx-gate1"
reset; runs "$(run_json check completed '"success"')" "$(run_json e2e in_progress null)"; gate 1
expect_eq "a running one is left too" "$OUT" "0 pass"

echo "-- without a handoff: as before"
reset; gate 0
expect_eq "every ruleset context is required" "$OUT" "1 fail"
expect_contains "absent is named" "$ERR" "fx-gate1"
reset; OUT="$(env CI_STATUS_QUEUE_HANDOFF=1 bash -c 'source "$1/scripts/lib/ci-status-check.sh"; rc=0; check_ci_status 7 acme/app 2>/dev/null || rc=$?; echo "$rc"' _ "$PROJ")"
expect_eq "the environment cannot say there is a handoff" "$OUT" "1"

echo "-- red or cancelled refuses, wherever it is reported"
reset; runs "$(run_json check completed '"success"')" "$(run_json e2e completed '"failure"')"; gate 1
expect_eq "a red left context" "$OUT" "1 fail"
expect_contains "named" "$ERR" "red, cancelled or skipped on this head: e2e"
reset; runs "$(run_json check completed '"success"')" "$(run_json e2e completed '"cancelled"')"; gate 1
expect_eq "a cancelled one" "$OUT" "1 fail"
reset; runs "$(run_json check completed '"success"')" "$(run_json e2e completed '"timed_out"' other-app)"; gate 1
expect_eq "another app's red run" "$OUT" "1 fail"
suite() { printf '{"name":"e2e","status":"completed","conclusion":"%s","app":{"slug":"github-actions"},"html_url":"","check_suite":{"id":%s}}' "$1" "$2"; }
reset; runs "$(run_json check completed '"success"')" "$(suite cancelled 1)" "$(suite success 2)"; gate 1
expect_eq "cancelled in an older suite, green in the newest" "$OUT" "0 pass"
reset; runs "$(run_json check completed '"success"')" "$(suite success 1)" "$(suite cancelled 2)"; gate 1
expect_eq "green in an older suite, cancelled in the newest" "$OUT" "1 fail"
reset; runs "$(run_json check completed '"success"')" "$(suite failure 1)" '{"name":"e2e","status":"completed","conclusion":"success","app":{"slug":"other-app"},"check_suite":{"id":9}}'; gate 1
expect_eq "another app's newer green does not cover a red run" "$OUT" "1 fail"
reset; runs "$(run_json check completed '"success"')" "$(run_json e2e completed '"skipped"')"; gate 1
expect_eq "a skipped one refuses: GitHub would count it as passed" "$OUT" "1 fail"
reset; runs "$(run_json check completed '"success"')" "$(run_json e2e completed '"neutral"')"; gate 1
expect_eq "so does a neutral one" "$OUT" "1 fail"
reset; echo '[{"context":"fx-gate1","state":"failure"}]' > "$STUB/statuses.json"; gate 1
expect_eq "a red commit status" "$OUT" "1 fail"
reset; echo '[{"context":"fx-gate1","state":"success"},{"context":"fx-gate1","state":"failure"}]' > "$STUB/statuses.json"; gate 1
expect_eq "an older red status replaced by a green one" "$OUT" "0 pass"
reset; rm "$STUB/statuses.json"; gate 1
expect_eq "unreadable statuses" "$OUT" "1 fail"

echo "-- the project's own list stays required"
reset; runs "$(run_json check completed '"failure"')"; gate 1
expect_eq "a red named check" "$OUT" "1 fail"
reset; runs; gate 1
expect_eq "an absent named check is not left to the queue" "${OUT%% *}" "1"

echo "-- a name that ends up required is not also named as left"
generated() { touch "$STUB/generated"; echo '[{"filename":"a.txt"}]' > "$STUB/files.json"; rules 1 check e2e "fulcrumaxe-ci / test"; }
reset; generated; runs "$(run_json check completed '"success"')" "$(run_json "fulcrumaxe-ci / test" completed '"success"')"; gate 1
expect_eq "passes with the generated job green" "$OUT" "0 pass"
expect_eq "only the others are named as left" "$(grep -F "left to GitHub's queue" <<< "$ERR")" "[ci-status] left to GitHub's queue: e2e"
expect_eq "the audit row agrees" "$(grep -c 'left to the queue: e2e, fulcrumaxe' "$WORK/audit.jsonl")" "0"
reset; generated; gate 1
expect_eq "absent, the generated job is still required" "${OUT%% *}" "1"

echo "-- anything that is not as it must be keeps the full set"
reset; rules 0 check e2e fx-gate1; gate 1
expect_eq "a ruleset without a merge queue" "$OUT" "1 fail"
reset; config '"check","more"'; runs "$(run_json check completed '"success"')" "$(run_json more completed '"success"')"; gate 1
expect_eq "a list that is not the committed one" "$OUT" "1 fail"
reset; git -C "$PROJ" update-ref -d refs/remotes/origin/main; gate 1
expect_eq "no default branch to compare with" "$OUT" "1 fail"
reset; printf '{}\n' > "$PROJ/.autonomous-team/config.json"; commit_as_main; gate 1
expect_eq "no list of the project's own" "$OUT" "1 fail"
reset; echo '{"contexts":["legacy"],"checks":[]}' > "$STUB/protection.json"; gate 1
expect_eq "a classic branch protection context stays required" "$OUT" "1 fail"
expect_contains "named" "$ERR" "legacy"
reset; rules 1 check e2e legacy; echo 500 > "$STUB/protection.fail"; gate 1
expect_eq "branch protection that cannot be read leaves nothing to the queue" "$OUT" "1 fail"
expect_contains "so every context is required" "$ERR" "e2e"

echo "-- a 404 on branch protection: the branch itself has to say there is none"
reset; branch non_admins legacy; rules 1 check e2e legacy; gate 1
expect_eq "a context the branch lists stays required" "$OUT" "1 fail"
expect_contains "named" "$ERR" "legacy"
reset; branch off legacy; gate 1
expect_eq "listed while enforcement is off: still required" "$OUT" "1 fail"
reset; branch non_admins; gate 1
expect_eq "enforced but nothing listed: unclear, full set" "$OUT" "1 fail"
reset; rm "$STUB/branch.json"; gate 1
expect_eq "the branch cannot be read: full set" "$OUT" "1 fail"
reset; echo '{"protection":{}}' > "$STUB/branch.json"; gate 1
expect_eq "no answer in it: full set" "$OUT" "1 fail"
reset; gate 1
expect_contains "the audit row names what was left" "$(cat "$WORK/audit.jsonl")" "left to the queue: e2e, fx-gate1"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
