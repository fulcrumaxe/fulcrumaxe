#!/usr/bin/env bash
# tests/test_refresh_gate_label.sh — hermetic tests for
# scripts/refresh-gate-label.sh (D#2535).
#
# All tests stub `gh` on PATH — no real network calls, no real repo mutation.
# The real-GitHub-behaviour half of this Spec (a second add-label producing
# NO new `labeled` event, and this helper producing one) is demonstrated
# separately, against a real PR, per the Discussion's Gate 2 bar — a mock
# cannot prove anything about GitHub's own no-op behaviour, only about this
# script's logic given that behaviour as an assumption. That assumption is
# exactly what this stub encodes: a repeated add-label call here is a true
# no-op (it does not append to the mutation log), matching what D#2535
# measured on PR #155's real timeline.
#
# Covers:
#   1. Label absent on the PR -> plain add. One mutation, no remove.
#   2. Label already present on the PR -> remove then add. Two mutations,
#      in that order, and the label reads back present afterward.
#   3. A NACK label (scripts/lib/merge-gate-labels.sh) is refused by name —
#      nonzero exit, zero mutations, regardless of whether it was present.
#   4. Usage error (missing pr or label) exits nonzero before any gh call.
#   5. THE FIX-ROUND WINDOW: label present, the add fails once (simulated
#      403), the retry succeeds -> label still present at the end, exit 0.
#      This is the exact scenario the code-reviewer reproduced against PR
#      #170's original single-shot add.
#   6. Label present, every add attempt fails (persistent outage) -> the
#      script exits nonzero with a CRITICAL, named remediation message
#      rather than exiting silently.
#   7. Label absent, every add attempt fails -> exit nonzero, but nothing
#      was ever removed, so state is unchanged (label still absent, same as
#      before the script ran) and the message says so plainly, not CRITICAL.
#
# Usage:
#   bash tests/test_refresh_gate_label.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REFRESH_SH="$REPO_ROOT/scripts/refresh-gate-label.sh"
MERGE_GATE_LABELS_LIB="$REPO_ROOT/scripts/lib/merge-gate-labels.sh"
# shellcheck source=../scripts/lib/merge-gate-labels.sh
source "$MERGE_GATE_LABELS_LIB"

PASS=0
FAIL=0
ERRORS=()

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1 — ${2:-}"; FAIL=$((FAIL + 1)); ERRORS+=("$1: ${2:-}"); }

assert_eq() {
  local label="$1" actual="$2" expected="$3"
  if [[ "$actual" == "$expected" ]]; then pass "$label"; else fail "$label" "got '$actual', expected '$expected'"; fi
}

# ── Stub `gh` builder ──────────────────────────────────────────────────────
# Mirrors tests/test_verdict_label_relay.sh's stub: logs every call, answers
# the GraphQL PR-node-id / label-id lookups gh-label.sh needs on the
# worktree/GraphQL path (forced on via GH_LABEL_FORCE_WORKTREE=1 below, so
# this suite exercises the same code path the sandbox forces in a real
# worktree), and tracks addLabelsToLabelable / removeLabelsFromLabelable
# mutations in order so tests can assert both count and sequence.
#
# `gh pr view <pr> --json labels --jq '.labels[].name'` — the call
# refresh-gate-label.sh makes directly — returns the state file's contents
# one label per line, matching real gh --jq output for that expression.
#
# GH_STUB_ADD_FAIL_COUNT (optional): number of times the NEXT
# addLabelsToLabelable calls for a given PR+label should fail before
# succeeding (simulating a transient 403 — D#2535 fix round). Each failing
# call is logged as "... FAILED (simulated)" and exits nonzero without
# touching label state, exactly like a real rejected mutation. A count high
# enough to outlast the script's own retry budget simulates a persistent
# outage instead of a transient one.
build_gh_stub() {
  local bindir="$1"
  mkdir -p "$bindir"
  cat > "$bindir/gh" <<'STUB'
#!/usr/bin/env bash
LOG="${GH_STUB_LOG:?GH_STUB_LOG not set}"
MUT_LOG="${GH_STUB_LOG}.mutations"
STATE_DIR="${GH_STUB_STATE_DIR:?GH_STUB_STATE_DIR not set}"
echo "CALL: $*" >> "$LOG"

if [[ "${1:-}" == "pr" && "${2:-}" == "view" && "$*" == *headRefOid* && -n "${GH_STUB_HEAD:-}" ]]; then
  # GH_STUB_UNREADABLE: the numbers of the reads that fail, such as "2 3".
  echo x >> "$LOG.head-reads"
  read_no="$(wc -l < "$LOG.head-reads")"
  [[ " ${GH_STUB_UNREADABLE:-} " == *" ${read_no// /} "* ]] && exit 1
  # GH_STUB_HEAD_AFTER: what the head is once something has been added.
  if [[ -n "${GH_STUB_HEAD_AFTER:-}" ]] && grep -q addLabelsToLabelable "$MUT_LOG" 2>/dev/null; then
    echo "$GH_STUB_HEAD_AFTER"
  else
    echo "$GH_STUB_HEAD"
  fi
  exit 0
fi

if [[ "${1:-}" == "pr" && "${2:-}" == "view" ]]; then
  pr="${3:-unknown}"
  state_file="$STATE_DIR/labels-$pr.txt"
  touch "$state_file"
  cat "$state_file"
  exit 0
fi

if [[ "${1:-}" == "api" && "${2:-}" == "graphql" ]]; then
  QUERY=""
  prev=""
  for a in "$@"; do
    if { [[ "$prev" == "-f" ]] || [[ "$prev" == "-F" ]]; } && [[ "$a" == query=* ]]; then
      QUERY="${a#query=}"
    fi
    prev="$a"
  done

  if [[ "$QUERY" == *"pullRequest(number:"* ]]; then
    echo '{"data":{"repository":{"pullRequest":{"id":"PR_NODE_1"}}}}'
    exit 0
  fi

  if [[ "$QUERY" == *"label(name:"* ]]; then
    LBL=""
    prev=""
    for a in "$@"; do
      if [[ "$prev" == "-f" ]] && [[ "$a" == label=* ]]; then
        LBL="${a#label=}"
      fi
      prev="$a"
    done
    echo "{\"data\":{\"repository\":{\"label\":{\"id\":\"LBL_${LBL}\"}}}}"
    exit 0
  fi

  if [[ "$QUERY" == *"addLabelsToLabelable"* ]]; then
    pr="${GH_STUB_CURRENT_PR:-unknown}"
    label="${GH_STUB_CURRENT_LABEL:-unknown}"
    failfile="$STATE_DIR/add-fail-remaining-$pr-$label"
    remaining=0
    if [[ -f "$failfile" ]]; then
      remaining="$(cat "$failfile")"
    elif [[ -n "${GH_STUB_ADD_FAIL_COUNT:-}" ]]; then
      remaining="$GH_STUB_ADD_FAIL_COUNT"
    fi
    if [[ "$remaining" -gt 0 ]]; then
      remaining=$((remaining - 1))
      echo "$remaining" > "$failfile"
      echo "MUTATE addLabelsToLabelable $label FAILED (simulated)" >> "$MUT_LOG"
      echo "simulated: 403 secondary rate limit" >&2
      exit 1
    fi
    echo "MUTATE addLabelsToLabelable $label" >> "$MUT_LOG"
    # A real re-add of a label already on the issue is a no-op: GitHub writes
    # no new event and the label set doesn't change. Mirror that here so a
    # test that forgets to remove first cannot pass by accident.
    if ! grep -qx -- "$label" "$STATE_DIR/labels-$pr.txt" 2>/dev/null; then
      echo "$label" >> "$STATE_DIR/labels-$pr.txt"
    fi
    echo '{"data":{"addLabelsToLabelable":{"clientMutationId":null}}}'
    exit 0
  fi

  if [[ "$QUERY" == *"removeLabelsFromLabelable"* ]]; then
    pr="${GH_STUB_CURRENT_PR:-unknown}"
    label="${GH_STUB_CURRENT_LABEL:-unknown}"
    echo "MUTATE removeLabelsFromLabelable $label" >> "$MUT_LOG"
    if [[ -f "$STATE_DIR/labels-$pr.txt" ]]; then
      grep -v -x -F "$label" "$STATE_DIR/labels-$pr.txt" > "$STATE_DIR/labels-$pr.txt.tmp" 2>/dev/null || true
      mv "$STATE_DIR/labels-$pr.txt.tmp" "$STATE_DIR/labels-$pr.txt" 2>/dev/null || true
    fi
    exit 0
  fi

  echo '{"data":{}}'
  exit 0
fi

echo '{"data":{}}'
exit 0
STUB
  chmod +x "$bindir/gh"
}

mutations_of() {
  local mut_log="${GH_STUB_LOG}.mutations"
  [[ -f "$mut_log" ]] && cat "$mut_log" || true
}

mutation_count() {
  local mut_log="${GH_STUB_LOG}.mutations"
  [[ -f "$mut_log" ]] && wc -l < "$mut_log" | tr -d ' ' || echo 0
}

# ── Common test env ──────────────────────────────────────────────────────────
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
STUB_BIN="$TEST_DIR/bin"
build_gh_stub "$STUB_BIN"
export PATH="$STUB_BIN:$PATH"
export GH_LABEL_FORCE_WORKTREE=1
export GH_STUB_STATE_DIR="$TEST_DIR/state"
mkdir -p "$GH_STUB_STATE_DIR"
# Resolve unambiguously to a fixed slug for every case below — the real
# resolver is exercised by other suites (repo-resolve.sh isn't new here).
# refresh-gate-label.sh resolves through _require_code_repo (repo-resolve.sh)
# directly, not through gh-label.sh's LABEL_REPO override, so both need
# setting: AUTONOMOUS_TEAM_REPO for the former, LABEL_REPO for the latter.
export AUTONOMOUS_TEAM_REPO="fulcrumaxe/fulcrumaxe"
export LABEL_REPO="fulcrumaxe/fulcrumaxe"
# Every test below runs the retry loop at test speed, not real backoff time.
export REFRESH_GATE_LABEL_RETRY_SECONDS=0
# A label is only set on a reviewed head: the stub PR is at HEAD_A throughout.
# With a head answered a receipt is written, so the engine state is scratch.
HEAD_A="$(printf 'a%.0s' {1..40})"
HEAD_B="$(printf 'b%.0s' {1..40})"
export GH_STUB_HEAD="$HEAD_A"
export AUTONOMOUS_TEAM_STATE_DIR="$TEST_DIR/engine-state"

# ── Test 1: label absent -> plain add ────────────────────────────────────────
echo "Test 1: label absent on the PR -> plain add (one mutation, no remove)"
export GH_STUB_LOG="$TEST_DIR/log1"
export GH_STUB_CURRENT_PR=501
export GH_STUB_CURRENT_LABEL="code-review-passed"
unset GH_STUB_ADD_FAIL_COUNT
bash "$REFRESH_SH" 501 code-review-passed "$HEAD_A" >"$TEST_DIR/out1.txt" 2>&1
RC=$?
assert_eq "test1: exit 0" "$RC" "0"
assert_eq "test1: exactly one mutation" "$(mutation_count)" "1"
assert_eq "test1: the one mutation is an add, not a remove" \
  "$(mutations_of)" "MUTATE addLabelsToLabelable code-review-passed"
FINAL=$(cat "$GH_STUB_STATE_DIR/labels-501.txt" 2>/dev/null || true)
assert_eq "test1: label present after refresh" "$FINAL" "code-review-passed"

# ── Test 2: label already present -> remove then add ────────────────────────
echo "Test 2: label already present -> remove then add (two mutations, in order)"
export GH_STUB_LOG="$TEST_DIR/log2"
export GH_STUB_CURRENT_PR=502
export GH_STUB_CURRENT_LABEL="code-review-passed"
unset GH_STUB_ADD_FAIL_COUNT
echo "code-review-passed" > "$GH_STUB_STATE_DIR/labels-502.txt"
bash "$REFRESH_SH" 502 code-review-passed "$HEAD_A" >"$TEST_DIR/out2.txt" 2>&1
RC=$?
assert_eq "test2: exit 0" "$RC" "0"
assert_eq "test2: exactly two mutations" "$(mutation_count)" "2"
EXPECTED_SEQ=$'MUTATE removeLabelsFromLabelable code-review-passed\nMUTATE addLabelsToLabelable code-review-passed'
assert_eq "test2: remove happens before add" "$(mutations_of)" "$EXPECTED_SEQ"
FINAL=$(cat "$GH_STUB_STATE_DIR/labels-502.txt" 2>/dev/null || true)
assert_eq "test2: label still present after refresh" "$FINAL" "code-review-passed"
if grep -q "already present on PR #502 — removing then re-adding" "$TEST_DIR/out2.txt"; then
  pass "test2: helper narrates the remove-then-add path"
else
  fail "test2: helper narrates the remove-then-add path" "$(cat "$TEST_DIR/out2.txt")"
fi

# ── Test 3: NACK labels are refused by name, no mutation ────────────────────
echo "Test 3: NACK labels refused — zero mutations, nonzero exit"
PR_COUNTER=600
for nack_label in "${MERGE_GATE_NACK_LABELS[@]}"; do
  PR_COUNTER=$((PR_COUNTER + 1))
  export GH_STUB_LOG="$TEST_DIR/log-nack-$PR_COUNTER"
  export GH_STUB_CURRENT_PR="$PR_COUNTER"
  export GH_STUB_CURRENT_LABEL="$nack_label"
  unset GH_STUB_ADD_FAIL_COUNT
  bash "$REFRESH_SH" "$PR_COUNTER" "$nack_label" "$HEAD_A" >"$TEST_DIR/out-nack-$PR_COUNTER.txt" 2>&1
  RC=$?
  if [[ "$RC" -ne 0 ]]; then
    pass "test3: refuses NACK label '$nack_label' (nonzero exit)"
  else
    fail "test3: refuses NACK label '$nack_label' (nonzero exit)" "got rc=0"
  fi
  assert_eq "test3: zero mutations for '$nack_label'" "$(mutation_count)" "0"
done

# ── Test 4: usage error exits nonzero before any gh call ────────────────────
echo "Test 4: missing args -> usage error, no gh call"
export GH_STUB_LOG="$TEST_DIR/log-usage"
export GH_STUB_CURRENT_PR=""
export GH_STUB_CURRENT_LABEL=""
unset GH_STUB_ADD_FAIL_COUNT
bash "$REFRESH_SH" 700 >"$TEST_DIR/out-usage.txt" 2>&1
RC=$?
if [[ "$RC" -ne 0 ]]; then
  pass "test4: missing label argument exits nonzero"
else
  fail "test4: missing label argument exits nonzero" "got rc=0"
fi
if [[ ! -f "$GH_STUB_LOG" ]]; then
  pass "test4: no gh call made before the usage error"
else
  fail "test4: no gh call made before the usage error" "$(cat "$GH_STUB_LOG")"
fi

# ── Test 5: THE FIX-ROUND WINDOW — transient add failure, retry recovers ────
# This reproduces the code-reviewer's exact finding on PR #170: remove
# succeeds, the re-add hits a simulated 403 once, and the label must still
# be present at the end — not left stripped just because the first add
# attempt failed.
echo "Test 5: label present, add fails once (simulated 403), retry recovers -> label still present"
export GH_STUB_LOG="$TEST_DIR/log5"
export GH_STUB_CURRENT_PR=503
export GH_STUB_CURRENT_LABEL="code-review-passed"
export GH_STUB_ADD_FAIL_COUNT=1
export REFRESH_GATE_LABEL_MAX_ADD_ATTEMPTS=3
echo "code-review-passed" > "$GH_STUB_STATE_DIR/labels-503.txt"
bash "$REFRESH_SH" 503 code-review-passed "$HEAD_A" >"$TEST_DIR/out5.txt" 2>&1
RC=$?
assert_eq "test5: exit 0 once the retry succeeds" "$RC" "0"
FINAL=$(cat "$GH_STUB_STATE_DIR/labels-503.txt" 2>/dev/null || true)
assert_eq "test5: label present after the window (never left stripped)" "$FINAL" "code-review-passed"
EXPECTED_SEQ5=$'MUTATE removeLabelsFromLabelable code-review-passed\nMUTATE addLabelsToLabelable code-review-passed FAILED (simulated)\nMUTATE addLabelsToLabelable code-review-passed'
assert_eq "test5: remove, failed add, successful retry — in that order" "$(mutations_of)" "$EXPECTED_SEQ5"
if grep -q "add attempt 1/3 failed" "$TEST_DIR/out5.txt"; then
  pass "test5: helper reports the failed attempt"
else
  fail "test5: helper reports the failed attempt" "$(cat "$TEST_DIR/out5.txt")"
fi
if grep -q "applied fresh on PR #503" "$TEST_DIR/out5.txt"; then
  pass "test5: helper reports the eventual success"
else
  fail "test5: helper reports the eventual success" "$(cat "$TEST_DIR/out5.txt")"
fi
unset REFRESH_GATE_LABEL_MAX_ADD_ATTEMPTS
unset GH_STUB_ADD_FAIL_COUNT

# ── Test 6: label present, every add attempt fails -> loud, named failure ───
# No bounded retry can out-wait a fully down API. What must never happen is
# silence: the script must exit nonzero and say exactly what state the PR is
# in and how to fix it by hand.
echo "Test 6: label present, every add attempt fails (persistent outage) -> CRITICAL, not silent"
export GH_STUB_LOG="$TEST_DIR/log6"
export GH_STUB_CURRENT_PR=504
export GH_STUB_CURRENT_LABEL="code-review-passed"
export GH_STUB_ADD_FAIL_COUNT=99
export REFRESH_GATE_LABEL_MAX_ADD_ATTEMPTS=2
echo "code-review-passed" > "$GH_STUB_STATE_DIR/labels-504.txt"
bash "$REFRESH_SH" 504 code-review-passed "$HEAD_A" >"$TEST_DIR/out6.txt" 2>&1
RC=$?
if [[ "$RC" -ne 0 ]]; then
  pass "test6: exits nonzero when every attempt fails"
else
  fail "test6: exits nonzero when every attempt fails" "got rc=0"
fi
if grep -q "CRITICAL.*'code-review-passed' was present on PR #504" "$TEST_DIR/out6.txt" \
  && grep -q "refresh-gate-label.sh 504 code-review-passed $HEAD_A fulcrumaxe/fulcrumaxe" "$TEST_DIR/out6.txt" \
  && ! grep -q -- "--add-label" "$TEST_DIR/out6.txt"; then
  pass "test6: CRITICAL message names the PR, the label, and the exact remediation command"
else
  fail "test6: CRITICAL message names the PR, the label, and the exact remediation command" "$(cat "$TEST_DIR/out6.txt")"
fi
if [[ -f "${GH_STUB_LOG}.mutations" ]]; then
  ADD_ATTEMPTS_6=$(grep -c "MUTATE addLabelsToLabelable code-review-passed FAILED" "${GH_STUB_LOG}.mutations")
else
  ADD_ATTEMPTS_6=0
fi
assert_eq "test6: exactly REFRESH_GATE_LABEL_MAX_ADD_ATTEMPTS add attempts were made" "$ADD_ATTEMPTS_6" "2"
unset REFRESH_GATE_LABEL_MAX_ADD_ATTEMPTS
unset GH_STUB_ADD_FAIL_COUNT

# ── Test 7: label absent, every add attempt fails -> unchanged, not CRITICAL ─
# Nothing was ever removed here, so a failed first-time add leaves the PR
# exactly as it started (label absent). This must be reported as a plain
# failure, not as the CRITICAL "label was stripped" case — nothing was lost.
echo "Test 7: label absent, every add attempt fails -> state unchanged, no CRITICAL wording"
export GH_STUB_LOG="$TEST_DIR/log7"
export GH_STUB_CURRENT_PR=505
export GH_STUB_CURRENT_LABEL="code-review-passed"
export GH_STUB_ADD_FAIL_COUNT=99
export REFRESH_GATE_LABEL_MAX_ADD_ATTEMPTS=2
rm -f "$GH_STUB_STATE_DIR/labels-505.txt"
bash "$REFRESH_SH" 505 code-review-passed "$HEAD_A" >"$TEST_DIR/out7.txt" 2>&1
RC=$?
if [[ "$RC" -ne 0 ]]; then
  pass "test7: exits nonzero when every attempt fails"
else
  fail "test7: exits nonzero when every attempt fails" "got rc=0"
fi
FINAL7=$(cat "$GH_STUB_STATE_DIR/labels-505.txt" 2>/dev/null || true)
assert_eq "test7: label still absent — matches its starting state" "$FINAL7" ""
if [[ -f "${GH_STUB_LOG}.mutations" ]]; then
  REMOVE_CALLS_7=$(grep -c "MUTATE removeLabelsFromLabelable" "${GH_STUB_LOG}.mutations")
else
  REMOVE_CALLS_7=0
fi
assert_eq "test7: nothing was ever removed (it was never present)" "$REMOVE_CALLS_7" "0"
if grep -q "CRITICAL" "$TEST_DIR/out7.txt"; then
  fail "test7: no CRITICAL wording — nothing was lost" "$(cat "$TEST_DIR/out7.txt")"
else
  pass "test7: no CRITICAL wording — nothing was lost"
fi
if grep -q "state is unchanged" "$TEST_DIR/out7.txt"; then
  pass "test7: message says state is unchanged"
else
  fail "test7: message says state is unchanged" "$(cat "$TEST_DIR/out7.txt")"
fi
unset REFRESH_GATE_LABEL_MAX_ADD_ATTEMPTS
unset GH_STUB_ADD_FAIL_COUNT

# ── Test 8: a standing blocking label of the same gate stops the refresh ────
echo "Test 8: blocking label of the same gate is on -> refused, nothing changed"
n=800
for pair in code-review-passed:code-review-needs-fix security-review-passed:security-needs-fix \
  security-review-passed:security-issue security-review-passed:security-review-needs-fix \
  acceptance-passed:acceptance-failed; do
  n=$((n + 1))
  export GH_STUB_LOG="$TEST_DIR/log-$n"
  export GH_STUB_CURRENT_PR="$n"
  export GH_STUB_CURRENT_LABEL="${pair%%:*}"
  printf '%s\n' "${pair%%:*}" "${pair##*:}" > "$GH_STUB_STATE_DIR/labels-$n.txt"
  bash "$REFRESH_SH" "$n" "${pair%%:*}" "$HEAD_A" >"$TEST_DIR/out-$n.txt" 2>&1
  RC=$?
  assert_eq "test8: ${pair%%:*} with ${pair##*:} is refused" "$RC" "1"
  assert_eq "test8: no mutation with ${pair##*:}" "$(mutation_count)" "0"
done

# ── Test 9: the pass label is only set on the head that was reviewed ────────
echo "Test 9: reviewed head, moved head, a head that moves while labelling, another repository"
head_case() { # <number> <head now> <head after an add> <script args...>
  local n="$1"
  export GH_STUB_LOG="$TEST_DIR/log$n" GH_STUB_CURRENT_PR="$n" GH_STUB_CURRENT_LABEL="code-review-passed"
  export GH_STUB_HEAD="$2" GH_STUB_HEAD_AFTER="$3"
  shift 3
  : > "$GH_STUB_STATE_DIR/labels-$n.txt"
  bash "$REFRESH_SH" "$n" code-review-passed "$@" >"$TEST_DIR/out$n.txt" 2>&1
  RC=$?
  LABELS="$(cat "$GH_STUB_STATE_DIR/labels-$n.txt")"
}

head_case 901 "$HEAD_A" "" "$HEAD_A"
assert_eq "test9: unmoved head is labelled" "$RC:$LABELS" "0:code-review-passed"

head_case 902 "$HEAD_B" "" "$HEAD_A"
assert_eq "test9: moved head gets no label" "$RC:$LABELS:$(mutation_count)" "1::0"

head_case 903 "$HEAD_A" "" "abc123"
assert_eq "test9: a short sha is refused" "$RC:$LABELS:$(mutation_count)" "1::0"

head_case 904 "$HEAD_A" "" ""
assert_eq "test9: an empty sha is refused" "$RC:$LABELS:$(mutation_count)" "1::0"

head_case 905 "$HEAD_A" "$HEAD_B" "$HEAD_A"
assert_eq "test9: head moving during the add leaves no label" "$RC:$LABELS" "1:"

head_case 906 "$HEAD_A" "" "$HEAD_A" "acme/plans"
assert_eq "test9: a PR in another repository is labelled" "$RC:$LABELS" "0:code-review-passed"
if grep -q -- "--repo acme/plans" "$TEST_DIR/log906" && ! grep -q -- "--repo fulcrumaxe/fulcrumaxe" "$TEST_DIR/log906" \
  && grep -q "owner=acme" "$TEST_DIR/log906" && ! grep -q "owner=fulcrumaxe" "$TEST_DIR/log906"; then
  pass "test9: every call went to the named repository"
else
  fail "test9: every call went to the named repository" "$(cat "$TEST_DIR/log906")"
fi

# No sha at all, and a LABEL_REPO pointing elsewhere.
export GH_STUB_LOG="$TEST_DIR/log907" GH_STUB_CURRENT_PR=907 GH_STUB_HEAD="$HEAD_A" GH_STUB_HEAD_AFTER=""
: > "$GH_STUB_STATE_DIR/labels-907.txt"
bash "$REFRESH_SH" 907 code-review-passed >"$TEST_DIR/out907.txt" 2>&1
RC=$?
assert_eq "test9: no sha is refused" "$RC:$(cat "$GH_STUB_STATE_DIR/labels-907.txt"):$(mutation_count)" "1::0"

export GH_STUB_LOG="$TEST_DIR/log908" GH_STUB_CURRENT_PR=908
: > "$GH_STUB_STATE_DIR/labels-908.txt"
LABEL_REPO="acme/elsewhere" bash "$REFRESH_SH" 908 code-review-passed "$HEAD_A" >"$TEST_DIR/out908.txt" 2>&1
RC=$?
assert_eq "test9: labelled despite a stray LABEL_REPO" "$RC" "0"
if grep -q "acme\|elsewhere" "$TEST_DIR/log908"; then
  fail "test9: a stray LABEL_REPO is not written to" "$(cat "$TEST_DIR/log908")"
else
  pass "test9: a stray LABEL_REPO is not written to"
fi

# ── Test 10: the receipt names the reviewed sha, not one looked up later ────
if grep -rq "$HEAD_B" "$AUTONOMOUS_TEAM_STATE_DIR" 2>/dev/null; then
  fail "test10: no receipt names a head that was not reviewed"
else
  pass "test10: no receipt names a head that was not reviewed"
fi
if grep -rq "$HEAD_A" "$AUTONOMOUS_TEAM_STATE_DIR" 2>/dev/null; then
  pass "test10: the receipt records the reviewed sha"
else
  fail "test10: the receipt records the reviewed sha" "$(find "$AUTONOMOUS_TEAM_STATE_DIR" -type f | head)"
fi
# The read after the add fails once, then twice.
export GH_STUB_UNREADABLE="2"
head_case 909 "$HEAD_A" "" "$HEAD_A"
assert_eq "test10: read again, label kept" "$RC:$LABELS" "0:code-review-passed"
export GH_STUB_UNREADABLE="2 3"
head_case 910 "$HEAD_A" "" "$HEAD_A"
if [[ "$RC:$LABELS" == "1:" ]] && grep -q "could not read the head while labelling" "$TEST_DIR/out910.txt" \
    && ! grep -q moved "$TEST_DIR/out910.txt"; then
  pass "test10: unreadable twice, label removed and said why"
else
  fail "test10: unreadable twice, label removed and said why" "$RC:$LABELS $(cat "$TEST_DIR/out910.txt")"
fi
unset GH_STUB_HEAD GH_STUB_HEAD_AFTER GH_STUB_UNREADABLE

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo "=== $PASS passed, $FAIL failed ==="
if [[ "$FAIL" -gt 0 ]]; then
  echo "Failures:"
  for e in "${ERRORS[@]}"; do echo "  - $e"; done
  exit 1
fi
exit 0
