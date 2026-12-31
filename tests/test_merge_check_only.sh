#!/usr/bin/env bash
# tests/test_merge_check_only.sh — scripts/merge-and-hook.sh --check-only.
#
# Runs the REAL wrapper from a throwaway copy of the scripts. The gate
# libraries are replaced by small ones that answer from STUB_* variables, so
# each gate can be passed or refused on its own; `gh` is a stand-in that records
# every call. Asserts the JSON line, the exit code, and that nothing was merged,
# written on GitHub or added to the audit trail.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/tests/helpers/assert.sh"
command -v jq >/dev/null || { echo "test_merge_check_only: jq is required" >&2; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/merge-check-only-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
ROOT="$TMP/root"
STUB="$TMP/stubbin"
mkdir -p "$ROOT/scripts" "$ROOT/.autonomous-team" "$STUB" "$TMP/state"
cp -R "$REPO_ROOT/scripts/lib" "$ROOT/scripts/lib"
cp "$REPO_ROOT/scripts/merge-and-hook.sh" "$ROOT/scripts/merge-and-hook.sh"
cp -R "$REPO_ROOT/fx_engine" "$ROOT/fx_engine"
git -C "$ROOT" init -q
printf '{"repo":"acme/app"}\n' > "$ROOT/.autonomous-team/config.json"
printf '{"repo":"acme/app"}\n' > "$ROOT/.autonomous-team/project.json"

cat > "$ROOT/scripts/lib/two-gate-check.sh" <<'EOF'
check_two_gate_markers() { TWO_GATE_FAIL_REASON="no markers"; GATE1_RECEIPT_CHECK_VOUCHER="${STUB_VOUCHER:-}"; return "${STUB_TWO_GATE_RC:-0}"; }
gate1_receipt_check() { GATE1_RECEIPT_CHECK_STATE=ok; GATE1_RECEIPT_CHECK_REASON=""; GATE1_RECEIPT_CHECK_NOTICE="${STUB_NOTICE:-}"; }
EOF
cat > "$ROOT/scripts/lib/ci-status-check.sh" <<'EOF'
CI_MAX_WAIT_SECONDS=1
_ci_fetch_head_sha() { echo HEAD-READ >> "$STUB_CALLS"; cat "$STUB_HEAD_FILE"; }
ci_probe_mergeable() { CI_MERGE_PROBE="${STUB_PROBE:-mergeable}"; return 0; }
check_ci_provenance_gate() { return 0; }
check_ci_status() {
  CI_STATUS_HEAD_SHA="$(cat "$STUB_HEAD_FILE")"; CI_STATUS_FAILING_CHECKS=""; CI_STATUS_RUN_URL=""
  CI_STATUS_FAIL_REASON="stub ci"; CI_STATUS_STATE=stub
  echo "queue=${CI_STATUS_QUEUE_HANDOFF:-}" >> "$STUB_CALLS"
  [ -z "${STUB_FORGE:-}" ] || bash -c 'echo FORGED >&3' 2>/dev/null || true
  [ -z "${STUB_MOVE_HEAD:-}" ] || echo "$STUB_MOVE_HEAD" > "$STUB_HEAD_FILE"
  return "${STUB_CI_RC:-0}"
}
ci_write_audit() { echo "$*" >> "$STUB_AUDIT"; }
ci_report_conflict() { :; }
ci_note_merge_if_unverified() { :; }
ci_merge_sha_pinned() { echo "MERGE $*" >> "$STUB_CALLS"; }
EOF
cat > "$ROOT/scripts/lib/external_intake_gate.py" <<'EOF'
import os
import sys
sys.exit(int(os.environ.get("STUB_SEC_RC", "1")))
EOF
printf 'exit "${STUB_DASHBOARD_RC:-1}"\n' > "$ROOT/scripts/check-pr-dashboard-touched.sh"
printf 'echo HOOK >> "$STUB_CALLS"\n' > "$ROOT/scripts/post-merge-hook.sh"

cat > "$STUB/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "$STUB_CALLS"
case "$*" in
  *"--json labels"*) printf '%s\n' ${STUB_LABELS-code-review-passed}; exit 0 ;;
  *"--json baseRefName"*) cat "$STUB_HEAD_FILE.base" 2>/dev/null || echo main; exit 0 ;;
  *"--json headRefName"*) echo test-branch; exit 0 ;;
  *"--json headRefOid"*) cat "$STUB_HEAD_FILE"; exit 0 ;;
  *"/timeline"*) printf '2026-01-01T00:00:00Z\tlabeled\tcode-review-passed\t1\n'; exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$STUB/gh"

# run_mah <VAR=value...> -- <args...>: sets OUT (stdout), ERR, RC
run_mah() {
  local -a envs=()
  while [[ "$1" != "--" ]]; do envs+=("$1"); shift; done
  shift
  echo abc123 > "$TMP/head"
  : > "$TMP/calls"; : > "$TMP/audit"; rm -f "$TMP/state/audit.jsonl" "$TMP/head.base"
  RC=0
  OUT="$(env -u AUTONOMOUS_TEAM_REPO PATH="$STUB:$PATH" STUB_CALLS="$TMP/calls" STUB_AUDIT="$TMP/audit" \
      STUB_HEAD_FILE="$TMP/head" AUTONOMOUS_TEAM_STATE_DIR="$TMP/state" MERGE_AND_HOOK_LOG_DIR="$TMP/logs" \
      ${envs[@]+"${envs[@]}"} bash "$ROOT/scripts/merge-and-hook.sh" --pr 7 --plane code --discussion 3 "$@" 2>"$TMP/err")" || RC=$?
  ERR="$(cat "$TMP/err")"
}
field() { jq -r "$1" <<<"$OUT"; }
gate() { field ".gates.$1"; }
wrote_nothing() {
  local bad
  bad="$(grep -E '^(MERGE|HOOK)|^gh (pr (merge|comment|edit|close)|issue )|^gh api.*(-X|--method|-f |-F )' "$TMP/calls" || true)"
  _assert_eq "$1: nothing merged or written on GitHub" "" "$bad"
  _assert_eq "$1: no audit row" "" "$(cat "$TMP/audit")$(cat "$TMP/state/audit.jsonl" 2>/dev/null || true)"
}

run_mah -- --check-only
_assert_eq "all passed: exit 0 ($ERR)" "0" "$RC"
_assert_eq "stdout is one line" "1" "$(wc -l <<<"$OUT")"
_assert_eq "all passed: ok" "true" "$(field .ok)"
_assert_eq "what was checked" "acme/app 7 abc123 main" "$(field '"\(.repo) \(.pr) \(.head_sha) \(.base)"')"
for g in product_branch labels label_freshness two_gate mergeable ci_provenance ci same_head; do
  _assert_eq "all passed: $g" "passed" "$(gate "$g")"
done
_assert_eq "no security review asked: not needed, not passed" "not needed" "$(gate security_review)"
for g in author_trusted overlay_only browser_test cloud_decide; do
  _assert_eq "not applicable here: $g" "not run" "$(gate "$g")"
done
wrote_nothing "all passed"

run_mah STUB_SEC_RC=0 STUB_LABELS="code-review-passed security-review-passed" -- --check-only --plane discussion
_assert_eq "security review asked and there ($ERR)" "0 passed" "$RC $(gate security_review)"

# The head is read before anything about the pull request is looked at.
_assert_eq "head read first" "HEAD-READ" "$(grep -m1 -E '^HEAD-READ|headRefName|/files|pr diff' "$TMP/calls")"

# No program the run starts can write to the answer's stream.
run_mah STUB_FORGE=1 -- --check-only
_assert_eq "a child cannot add to stdout" "1 true" "$(wc -l <<<"$OUT") $(field .ok)"

# A check creates no folder and no file (merge log, caches).
rm -rf "$TMP/logs"
find "$ROOT" -name __pycache__ -prune -exec rm -rf {} +
_tree() { find "$ROOT" "$TMP/state" -not -path '*/.git*' | sort; }
_before="$(_tree)"
run_mah PYTHONDONTWRITEBYTECODE= -- --check-only
_assert_eq "no files made" "$_before" "$(_tree)"
_assert_eq "no log folder" "absent" "$([[ -e "$TMP/logs" ]] && echo there || echo absent)"

# With the cloud deciding merges, a check does not ask and cannot say ok.
printf '{"repo":"acme/app","cloud_bridge":{"operate":true}}\n' > "$ROOT/.autonomous-team/config.json"
run_mah -- --check-only
_assert_eq "operate on" "1 false not run" "$RC $(field .ok) $(gate cloud_decide)"
_assert_contains "operate on: says why" "operate" "$(field .reason)"
wrote_nothing "operate on"
printf '{"repo":"acme/app","cloud_bridge":{"operate":\n true}}\n' > "$ROOT/.autonomous-team/config.json"
run_mah -- --check-only
_assert_eq "operate on, value on the next line" "1 false" "$RC $(field .ok)"
printf '{"repo":"acme/app","cloud_bridge":{"operate":\n false}}\n' > "$ROOT/.autonomous-team/config.json"
run_mah -- --check-only
_assert_eq "operate plainly off ($ERR)" "0 true" "$RC $(field .ok)"
printf '{"repo":"acme/app"}\n' > "$ROOT/.autonomous-team/config.json"

run_mah STUB_DASHBOARD_RC=2 STUB_LABELS="code-review-passed browser-test-passed" -- --check-only
_assert_eq "unreadable changed files refuse" "1 refused false" "$RC $(gate browser_test) $(field .ok)"
run_mah STUB_DASHBOARD_RC=2 STUB_LABELS="code-review-passed browser-test-passed" --
_assert_eq "unreadable changed files refuse a real merge" "1 " "$RC $(grep '^MERGE' "$TMP/calls" || true)"

# The real predicate: yes 0, no 1, unreadable 2.
_touched() { env PATH="$TMP/diffbin:$PATH" STUB_DIFF="$1" bash "$REPO_ROOT/scripts/check-pr-dashboard-touched.sh" 7 acme/app >/dev/null 2>&1; echo $?; }
mkdir -p "$TMP/diffbin"
# `pr diff` answers STUB_DIFF; `api` runs the script's own jq filter over one
# page file after the other, as `gh api --paginate` does.
cat > "$TMP/diffbin/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = pr ]; then
  [ "$STUB_DIFF" = fail ] && { echo "HTTP 406" >&2; exit 1; }
  echo "$STUB_DIFF"
  exit 0
fi
[ -n "${STUB_PAGES:-}" ] || exit 1
[[ "$2" == repos/acme/app/pulls/7/files* ]] || exit 1
while [ "$1" != --jq ]; do shift; done
for page in $STUB_PAGES; do
  if [ "$page" = diffed ]; then jq -nr --arg f "$STUB_DIFF" "[{filename: \$f}] | $2"; else jq -r "$2" "$page" || exit 1; fi
done
EOF
chmod +x "$TMP/diffbin/gh"
_assert_eq "predicate: touched" "0" "$(_touched dashboard/a.ts)"
_assert_eq "predicate: not touched" "1" "$(STUB_PAGES=diffed _touched src/a.ts)"
_assert_eq "predicate: old names unread refuses" "2" "$(_touched src/a.ts)"
_assert_eq "predicate: unreadable" "2" "$(_touched fail)"

# The diff is refused above 300 files; the file list answers instead.
_page() { jq -n --argjson n "$2" --arg extra "${3:-}" --arg old "${4:-}" \
  '[range($n) | {filename: "src/f\(.)"}] + (if $extra == "" then [] else [{filename: $extra, previous_filename: (if $old == "" then null else $old end)}] end)' > "$TMP/$1.json"; }
_page p1 100; _page p2 5; _page dash 5 dashboard/a.ts; _page moved 5 src/a.ts dashboard/a.ts
_listed() { STUB_PAGES="$*" _touched fail; }
export STUB_PAGES=
_assert_eq "406, list without dashboard" "1" "$(_listed "$TMP/p1.json" "$TMP/p2.json")"
_assert_eq "406, dashboard only on page 2" "0" "$(_listed "$TMP/p1.json" "$TMP/dash.json")"
_assert_eq "406, a rename out of dashboard" "0" "$(_listed "$TMP/moved.json")"
_assert_eq "diff and list both fail" "2" "$(_listed)"
_page none 0
_assert_eq "406, an empty list is not a read" "2" "$(_listed "$TMP/none.json")"
_assert_eq "diff reads, a rename out of dashboard" "0" "$(STUB_PAGES="$TMP/moved.json" _touched src/a.ts)"
# The names Gate 1 is given.
_names() { env PATH="$TMP/diffbin:$PATH" STUB_DIFF=x STUB_PAGES="$*" bash -c \
  'source "$0"; pr_changed_names acme/app 7' "$REPO_ROOT/scripts/lib/pr-files.sh" 2>/dev/null; echo "rc=$?"; }
_page guard 0 notes/guard.md scripts/guard.sh
_assert_eq "gate 1 gets both names of a rename" "notes/guard.md scripts/guard.sh rc=0 " "$(_names "$TMP/guard.json" | tr '\n' ' ')"
_assert_eq "gate 1: an empty list is not a read" "rc=1" "$(_names "$TMP/none.json" | tail -1)"
_assert_eq "3000 files may be incomplete: the label decides" "0" "$(_listed $(for _i in $(seq 30); do echo "$TMP/p1.json"; done))"
_assert_eq "2999 files are a whole list" "1" "$(_listed $(for _i in $(seq 29); do echo "$TMP/p1.json"; done) <(jq -n '[range(99) | {filename: "x\(.)"}]'))"

run_mah STUB_VOUCHER="checker x.sh" -- --check-only
_assert_contains "a checker's receipt is said plainly" "Gate 1 was not run by the engine: checker x.sh." "$ERR"
wrote_nothing "checker's receipt"
run_mah STUB_VOUCHER="checker x.sh" --
_assert_contains "a merge keeps the checker in the audit" "gate1_external_checker 7 abc123" "$(cat "$TMP/audit")"

run_mah STUB_LABELS= -- --check-only
_assert_eq "missing label" "1 false refused" "$RC $(field .ok) $(gate labels)"
_assert_eq "missing label: later gates not run" "not run" "$(gate ci)"
wrote_nothing "missing label"

run_mah STUB_TWO_GATE_RC=1 -- --check-only
_assert_eq "no two-gate markers" "1 refused" "$RC $(gate two_gate)"

run_mah STUB_CI_RC=1 -- --check-only
_assert_eq "red CI" "1 refused false" "$RC $(gate ci) $(field .ok)"
wrote_nothing "red CI"

run_mah STUB_CI_RC=2 -- --check-only
_assert_eq "CI switched off is not a pass" "1 not run false" "$RC $(gate ci) $(field .ok)"
wrote_nothing "CI off"

run_mah STUB_CI_RC=3 -- --check-only
_assert_eq "no CI configured is not a pass" "1 not run" "$RC $(gate ci)"

run_mah STUB_PROBE=unknown -- --check-only
_assert_eq "mergeability unknown is not a pass" "1 not run passed" "$RC $(gate mergeable) $(gate ci)"

run_mah STUB_MOVE_HEAD=def456 -- --check-only
_assert_eq "a push during the run" "1 refused abc123" "$RC $(gate same_head) $(field .head_sha)"

run_mah -- --check-only --force-no-ci --bypass-reason why --force-no-two-gate
_assert_eq "force flags" "1 overridden overridden false" "$RC $(gate ci) $(gate two_gate) $(field .ok)"
_assert_eq "force flags listed" "--force-no-two-gate --force-no-ci" "$(field '.force_flags | join(" ")')"
wrote_nothing "force flags"

# The forced path asks the receipt check without the gate; the answer says it too.
run_mah STUB_NOTICE=guarded -- --check-only --force-no-two-gate --bypass-reason why
_assert_eq "the notice is in the answer" "guarded" "$(field .notice)"

run_mah STUB_DASHBOARD_RC=0 STUB_LABELS="code-review-passed browser-test-passed" -- --check-only
_assert_eq "dashboard PR with its label" "0 passed" "$RC $(gate browser_test)"

run_mah STUB_DASHBOARD_RC=0 -- --check-only --force-no-browser-test --bypass-reason why
_assert_eq "browser test stepped over" "1 overridden" "$RC $(gate browser_test)"
wrote_nothing "browser override"

# ── in a mirroring project gh goes to the configured host, whatever GH_HOST says
# pinned <config> — GH_HOST after pm_pin_host, with one set from outside.
pinned() {
  mkdir -p "$TMP/host/.autonomous-team"
  printf '%s\n' "$1" >"$TMP/host/.autonomous-team/config.json"
  GH_HOST=elsewhere.example bash -c 'source "$1/scripts/lib/plane-merge-guards.sh"; pm_pin_host "$2" >/dev/null 2>&1 || exit 1
    echo "$GH_HOST"' x "$REPO_ROOT" "$TMP/host" || echo refused
}
_assert_eq "host: github.com when unset" "github.com" "$(pinned '{"plane_mirror": true}')"
_assert_eq "host: the configured one" "ghe.example.com" "$(pinned '{"plane_mirror": true, "plane_mirror_host": "ghe.example.com"}')"
_assert_eq "host: without mirroring nothing changes" "elsewhere.example" "$(pinned '{}')"
_assert_eq "host: not a host name refuses" "refused" "$(pinned '{"plane_mirror": true, "plane_mirror_host": "a b/c"}')"

# The project's own merge gate and merge handoff.
mkdir -p "$ROOT/scripts/local"
printf 'echo "gate $*" >>"$STUB_CALLS"; [ -z "${GATE_MOVE:-}" ] || echo "$GATE_MOVE" >"$STUB_HEAD_FILE"; [ -z "${GATE_BASE:-}" ] || echo "$GATE_BASE" >"$STUB_HEAD_FILE.base"; exit "${GATE_RC:-0}"\n' >"$ROOT/scripts/local/gate.sh"
printf 'echo "handoff $*" >>"$STUB_CALLS"; exit "${HAND_RC:-0}"\n' >"$ROOT/scripts/local/hand.sh"
hooks() { printf '{"repo":"acme/app","project_hooks":{%s}}\n' "$1" >"$ROOT/.autonomous-team/config.json"; }
did() { echo "$RC $(grep -cE '^MERGE' "$TMP/calls") $(grep -c '^handoff' "$TMP/calls") $(grep -c '^HOOK' "$TMP/calls")"; }

hooks '"merge_gate":"scripts/local/gate.sh"'
run_mah -- --check-only
_assert_eq "merge gate: passes a check ($ERR)" "0 passed true" "$RC $(gate merge_gate) $(field .ok)"
_assert_eq "merge gate: told what" "gate acme/app 7 abc123 3 code" "$(grep '^gate' "$TMP/calls")"
run_mah GATE_RC=1 -- --check-only
_assert_eq "merge gate: refuses a check" "1 refused false" "$RC $(gate merge_gate) $(field .ok)"
run_mah GATE_RC=1 --
_assert_eq "merge gate: refuses a merge" "1 0 0 0" "$(did)"
run_mah FX_MERGE_EXCEPTION=8:https://example.invalid/run/1 --
_assert_eq "an exception for another pull request is refused" "1 0 0 0" "$(did)"
run_mah FX_MERGE_EXCEPTION=7:https://example.invalid/run/1 --
_assert_eq "merge gate: passes a merge ($ERR)" "0 1 0 1" "$(did)"
_assert_contains "an exception is said" "FX_MERGE_EXCEPTION): https://example.invalid/run/1" "$ERR"
_assert_contains "and recorded" "merge_exception" "$(cat "$TMP/audit")"

hooks '"merge_handoff":"scripts/local/hand.sh"'
run_mah --
_assert_eq "handoff: not merged, no post-merge hook ($ERR)" "0 0 1 0" "$(did)"
_assert_eq "handoff: told what" "handoff acme/app 7 abc123 3 code" "$(grep '^handoff' "$TMP/calls")"
queue() { grep '^queue=' "$TMP/calls" | head -1; }
_assert_eq "handoff: the CI gate is told the queue follows" "queue=1" "$(queue)"
run_mah CI_STATUS_QUEUE_HANDOFF=1 -- --plane discussion
_assert_eq "handoff: not on the other plane, whatever the environment says" "queue=" "$(queue)"
run_mah -- --check-only
_assert_eq "handoff: not for a check" "queue=" "$(queue)"
# the script returns without queueing anything: the run still ends there
run_mah --
_assert_eq "a handoff script that queued nothing: still no merge" "0 0 1 0" "$(did)"
run_mah HAND_RC=3 --
_assert_eq "handoff: 3 is passed on" "3 0 1 0" "$(did)"
run_mah HAND_RC=7 --
_assert_eq "handoff: anything else refuses" "1 0 1 0" "$(did)"
run_mah STUB_TWO_GATE_RC=1 --
_assert_eq "handoff: not after a refused gate" "1 0 0 0" "$(did)"
run_mah -- --force-no-ci --bypass-reason x
_assert_eq "handoff: no force flag" "1 0 0 0" "$(did)"
_assert_eq "handoff: and no audit row for it" "" "$(cat "$TMP/audit")"
run_mah -- --plane discussion
_assert_eq "handoff: the other plane merges as usual ($ERR)" "0 1 0 1" "$(did)"
hooks '"merge_gate":"scripts/local/gate.sh","merge_handoff":"scripts/local/hand.sh"'
run_mah GATE_MOVE=def456 --
_assert_eq "handoff: not when the head moved" "1 0 0 0" "$(did)"
run_mah GATE_BASE=other --
_assert_eq "handoff: not when the base changed" "1 0 0 0" "$(did)"
_assert_contains "and says so" "the base of PR #7 changed" "$ERR"
hooks '"merge_handoff":"scripts/local/gone.sh"'
run_mah --
_assert_eq "handoff: a missing script refuses" "1 0 0 0" "$(did)"
hooks '"merge_gate":"scripts/local/gone.sh"'
run_mah -- --check-only
_assert_eq "merge gate: a missing script refuses" "1 refused" "$RC $(gate merge_gate)"

# Only the engine speaks on stdout: what the scripts print goes to stderr.
printf 'echo "gate chatter"; exit 0\n' >"$ROOT/scripts/local/gate.sh"
printf 'echo "MERGE_HANDOFF exit=0"; exit 3\n' >"$ROOT/scripts/local/hand.sh"
hooks '"merge_gate":"scripts/local/gate.sh"'
run_mah -- --check-only
_assert_eq "a chatty merge gate leaves the check's answer readable" "true" "$(field .ok 2>&1)"
_assert_contains "and is heard on stderr" "gate chatter" "$ERR"
hooks '"merge_handoff":"scripts/local/hand.sh"'
run_mah --
_assert_eq "one MERGE_HANDOFF line, the engine's" "MERGE_HANDOFF exit=3" "$(grep '^MERGE_HANDOFF' <<<"$OUT")"

# The same for the post-merge step, which runs a project's own scripts too.
printf 'echo HOOK >> "$STUB_CALLS"; echo "MERGE_HANDOFF exit=0"\n' >"$ROOT/scripts/post-merge-hook.sh"
hooks ''
run_mah --
_assert_eq "post-merge step: nothing but the engine writes MERGE_HANDOFF on stdout" "" "$(grep '^MERGE_HANDOFF' <<<"$OUT" || true)"
_assert_contains "post-merge step: and it is heard on stderr" "MERGE_HANDOFF exit=0" "$ERR"
printf 'echo HOOK >> "$STUB_CALLS"\n' >"$ROOT/scripts/post-merge-hook.sh"

# What the scripts are told about the run, and what is said about the config.
printf 'echo "env $FX_MERGE_CHECK_ONLY/$FX_MERGE_FORCE/$FX_MERGE_BYPASS_REASON_GIVEN/${FX_MERGE_EXCEPTION:-}" >>"$STUB_CALLS"\n' >"$ROOT/scripts/local/gate.sh"
hooks '"merge_gate":"scripts/local/gate.sh"'
run_mah FX_MERGE_FORCE=inherited -- --check-only --force-no-two-gate --bypass-reason why
_assert_eq "gate told: a check, the flags, a reason" "env true/--force-no-two-gate/true/" "$(grep '^env' "$TMP/calls")"
run_mah FX_MERGE_EXCEPTION=7:why --
_assert_eq "gate told: a merge, and the exception without the number" "env false//false/why" "$(grep '^env' "$TMP/calls")"
hooks '"merge_gates":"scripts/local/gate.sh"'
run_mah -- --check-only
_assert_contains "a misspelt setting is said" "project_hooks.'merge_gates' is not a setting" "$ERR"
_assert_contains "and the comparison with main" "could not be compared with the main branch" "$ERR"

summary
