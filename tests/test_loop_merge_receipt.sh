#!/usr/bin/env bash
# tests/test_loop_merge_receipt.sh — the merge step of both bash loops, run for
# real from a scratch project that has a test command: no merge without a test
# result for the exact head, one merge pinned to it with one. `gh` is a stub.
# loop-phased-step5.sh merges through its GH_MERGE=echo seam (a real `gh pr
# merge` is refused while its test seams are on); team-lead-iteration.sh's merge
# step is cut out of the script and calls the stub. The TypeScript loop has its
# own test: ts-backend/tests/loop/loop-phased-step5.receipt.test.ts.
set -uo pipefail

ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; printf '%s\n' "$2" | tail -15 | sed 's/^/      /'; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
P="$WORK/project"
export AUTONOMOUS_TEAM_STATE_DIR="$WORK/state"
unset FX_PROJECT_ROOT FX_ENGINE_DIR FX_LAYOUT REPO_ROOT AF_REPO_ROOT GATE1_RECEIPT_STATE_DIR AUTONOMOUS_TEAM_REPO
mkdir -p "$P/.autonomous-team" "$AUTONOMOUS_TEAM_STATE_DIR/blackboard/pr_state" "$WORK/bin"
cp -r "$ENGINE/scripts" "$ENGINE/fx_engine" "$P/"
printf '%s\n' '{"repo": "acme/widget", "tests": {"command": ["true"]}}' > "$P/.autonomous-team/config.json"
printf '%s\n' '{"repo": "acme/widget"}' > "$P/.autonomous-team/project.json"
git -C "$P" init -q
git -C "$P" add -A
git -C "$P" -c user.name=t -c user.email=t@example.invalid commit -qm project

HEAD_SHA="abcdef0123456789abcdef0123456789abcdef01"
OLD_SHA="0123456789012345678901234567890123456789"
cat > "$WORK/bin/gh" <<STUB
#!/bin/sh
echo "\$*" >> "$WORK/gh.log"
case "\$*" in
  *headRefOid*) echo "$HEAD_SHA" ;;
  *labels*) echo '["code-review-passed"]' ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

printf '%s\n' '{"gates": {"auto_merge": true, "phased_orchestration": true, "phased_code_review": true}}' > "$WORK/gates.json"
printf '{"discussions": [{"number": 71, "title": "t", "body": "<!-- STATUS:SPEC_READY --> spec"}], "generated_at": "%s"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$WORK/snapshot.json"

# step5: put PR 70 back into the merging phase and run the loop's step once.
# $1, if given, is the commit the CI gate reports.
step5() {
  printf '%s\n' '{"value": {"pr": 70, "discussion": 71, "phase": "merging", "spawned_phases": [], "completed_phases": [], "needs_security_review": false, "fix_cycle_count": 0, "respawn_count": 0, "last_envelope": {}, "blocked_reason": null, "created_at": "2026-01-01T00:00:00+00:00", "updated_at": "2026-01-01T00:00:00+00:00"}, "version": 1, "updated_at": "2026-01-01T00:00:00+00:00", "updated_by": "test"}' \
    > "$AUTONOMOUS_TEAM_STATE_DIR/blackboard/pr_state/70.json"
  OUT="$(cd "$P" && env AF_CONTROL_PLANE_CONFIG="$WORK/gates.json" SNAPSHOT_PATH="$WORK/snapshot.json" \
    STEP5_TEST_MODE=1 SPAWN_AGENT=echo GH_MERGE=echo HOOKS_DISABLED=1 DASHBOARD_TOUCHED=no \
    SECURITY_TRIGGER_RESULT=no DISCUSSING_MOCK='[]' CI_PASSED_SHA="${1:-$HEAD_SHA}" \
    HAS_LABEL_70_code_review_passed=yes bash "$P/scripts/loop-phased-step5.sh" 2>&1)"
  MERGES="$(grep -c '^GH_MERGE_ARGS:' <<<"$OUT")"
  PINNED="$(grep -c "^GH_MERGE_ARGS:.*--match-head-commit $HEAD_SHA" <<<"$OUT")"
}

# team_lead: the merge step of team-lead-iteration.sh with PR 70 needing a merge.
team_lead() {
  local body
  body="$(python3 -c 'import sys
s = open(sys.argv[1]).read()
a = s.index("else\n  for pr_entry in")
print(s[a:s.index("# ─────", a)].replace("else\n  for", "  for", 1).replace("bash \"$SCRIPT_DIR/post-merge-hook.sh\"", "true"))
' "$P/scripts/team-lead-iteration.sh")"
  : > "$WORK/gh.log"
  OUT="$(cd "$P" && bash -c 'set -uo pipefail
SCRIPT_DIR="$1/scripts"; TRUSTED_ROOT="$1"; REPO_ROOT="$1"; PROJECT_ROOT="$1"; CODE_REPO=acme/widget; DRY_RUN=false
log() { echo "LOG: $*"; }
dry() { eval "$*"; }
NEEDS_MERGE=("70:Some PR")
if true; then
'"$body" _ "$P" 2>&1)"
  MERGES="$(grep -c '^pr merge ' "$WORK/gh.log")"
  PINNED="$(grep -c "^pr merge .*--match-head-commit $HEAD_SHA" "$WORK/gh.log")"
}

# receipt <pr> <file's head> [tested head] [exit code]
receipt() {
  local file="$AUTONOMOUS_TEAM_STATE_DIR/gate1-receipts/acme__widget/$1-$2.json"
  mkdir -p "${file%/*}"
  python3 -c '
import json, sys
path, pr, tested, code = sys.argv[1:5]
json.dump({"schema": 1, "caller": {
    "pr": int(pr), "repo": "acme/widget", "pr_head_sha": tested, "tree_root": "/tmp/t",
    "gate1_runner_copy": "/tmp/op/run-pr-tests.sh", "gate1_containment": "NONE (same-uid)",
    "containment_probes": {}, "containment_verdict": "UNCONTAINED", "env": {},
    "written_at": "2026-01-01T00:00:00Z", "receipt_path": path},
  "head_reported": {"routing": [], "tests_run": [{"command": "true", "exit_code": int(code)}],
                    "partial": False, "measured_tree": {}}}, open(path, "w"))
' "$file" "$1" "${3:-$2}" "${4:-0}"
}

# expect <name> <merge calls>: and every call made is pinned to the head.
expect() {
  if [ "$MERGES" = "$2" ] && [ "$PINNED" = "$2" ]; then pass "$1"; else fail "$1: $MERGES merge call(s), $PINNED pinned" "$OUT"; fi
}

for loop in step5 team_lead; do
  rm -rf "$AUTONOMOUS_TEAM_STATE_DIR/gate1-receipts"
  "$loop"; expect "$loop: without a receipt no merge call is made" 0
  grep -q 'no test run is recorded for this commit' <<<"$OUT" || fail "$loop: the reason is not said" "$OUT"
  receipt 70 "$OLD_SHA"
  "$loop"; expect "$loop: a receipt for another head does not count" 0
  receipt 70 "$HEAD_SHA" "$OLD_SHA"
  "$loop"; expect "$loop: nor does that receipt copied under the head's name" 0
  receipt 70 "$HEAD_SHA" "$HEAD_SHA" 1
  "$loop"; expect "$loop: a failed test refuses" 0
  receipt 70 "$HEAD_SHA"
  "$loop"; expect "$loop: with a receipt for the head exactly one pinned call is made" 1
done

step5 "$OLD_SHA"; expect "step5: CI passed on another commit than the tested one, no merge" 0

# Both loops go past merge-and-hook.sh, so not with a merge gate or handoff of
# the project's own. A gate that would say no, a handoff, a missing script.
receipt 70 "$HEAD_SHA"
cp "$P/.autonomous-team/config.json" "$WORK/config.keep"
printf 'exit 1\n' > "$P/no.sh"
for hook in '"merge_gate":"no.sh"' '"merge_handoff":"no.sh"' '"merge_gate":"gone.sh"'; do
  printf '{"repo": "acme/widget", "tests": {"command": ["true"]}, "project_hooks": {%s}}\n' "$hook" > "$P/.autonomous-team/config.json"
  for loop in step5 team_lead; do
    "$loop"; expect "$loop: no merge with $hook" 0
    grep -q 'merge with scripts/merge-and-hook.sh' <<<"$OUT" || fail "$loop: the reason for $hook is not said" "$OUT"
  done
done
cp "$WORK/config.keep" "$P/.autonomous-team/config.json"
rm "$P/no.sh"

# Only the helper's plain "no" (status 1) lets a loop go on: not a helper that
# lacks the function, and not one that fails some other way.
cp "$P/scripts/lib/project-hooks.sh" "$WORK/hooks.keep"
for broken in 'unset -f ph_loop_refuses' 'ph_loop_refuses() { return 2; }'; do
  printf '\n%s\n' "$broken" >>"$P/scripts/lib/project-hooks.sh"
  for loop in step5 team_lead; do
    "$loop"; expect "$loop: no merge after '$broken'" 0
  done
  cp "$WORK/hooks.keep" "$P/scripts/lib/project-hooks.sh"
done

# The team-lead loop has no test mode: a result handed in through the environment
# is not one, whatever STEP5_TEST_MODE says.
rm -rf "$AUTONOMOUS_TEAM_STATE_DIR/gate1-receipts"
receipt 70 "$HEAD_SHA"
JSON="$(cat "$AUTONOMOUS_TEAM_STATE_DIR/gate1-receipts/acme__widget/70-$HEAD_SHA.json")"
rm -rf "$AUTONOMOUS_TEAM_STATE_DIR/gate1-receipts"
export STEP5_TEST_MODE=1 GATE1_RECEIPT_JSON_70="$JSON" GATE1_RECEIPT_HEAD_SHA_70="$HEAD_SHA" GATE1_RECEIPT_PR_BODY_70="Gate 1: PASS"
team_lead; expect "team_lead: a result in the environment does not get a merge" 0
unset STEP5_TEST_MODE GATE1_RECEIPT_JSON_70 GATE1_RECEIPT_HEAD_SHA_70 GATE1_RECEIPT_PR_BODY_70
receipt 70 "$HEAD_SHA"

# An installed project with no test command is not merged automatically, even
# with a receipt, and is told what to write.
printf '%s\n' '{"layout": 1}' > "$P/.autonomous-team/engine-install.json"
printf '%s\n' '{"repo": "acme/widget"}' > "$P/.autonomous-team/config.json"
git -C "$P" add -A
git -C "$P" -c user.name=t -c user.email=t@example.invalid commit -qm "no tests"
for loop in step5 team_lead; do
  "$loop"; expect "$loop: a project without a test command is not merged" 0
  grep -q '"tests": {"command"' <<<"$OUT" && pass "$loop: and is told the line to add" \
    || fail "$loop: the settings line is not named" "$OUT"
done

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
