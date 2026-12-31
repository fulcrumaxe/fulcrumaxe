#!/usr/bin/env bash
# tests/test_layout2_gate1_merge.sh -- gate1-invoke.sh + merge-and-hook.sh on a
# layout 2 install (engine under <project>/.fulcrumaxe/engine) and on layout 1.
#
# Live bug 117: on a cloud-installed engine the repo slug lookup read
# <engine>/.autonomous-team/config.json (absent on layout 2; the project's
# config.json carries no "repo" and the slug lives in project.json), and the
# Gate 1 receipt was written/read under a state dir that ignored the project's
# project.json state_dir, so merge-and-hook could never find a receipt.
#
# Everything runs in throwaway repos with a stub `gh` first on PATH. Nothing
# touches a real repository or the network. No AUTONOMOUS_TEAM_REPO or
# AUTONOMOUS_TEAM_STATE_DIR is exported: resolution must come from the project.
#
# Run: bash tests/test_layout2_gate1_merge.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/fx-layout2-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
# Isolate HOME: the default state dir is $HOME-relative, so a regression must
# land inside the fixture, never in the operator's real home.
export HOME="$WORK/home"
mkdir -p "$HOME"

SLUG="fixture-owner/layout-proj"
HEAD_TREE="$WORK/pr-head-tree"; mkdir -p "$HEAD_TREE"
SHA="abcdef0123456789abcdef0123456789abcdef01"
BIN="$WORK/bin"
CALL_LOG="$WORK/gh-calls.log"
mkdir -p "$BIN"

# stub gh: logs calls; answers only what these two scripts ask about.
cat > "$BIN/gh" <<'EOF'
#!/usr/bin/env bash
# fx-test-gh
ARGS="$*"
echo "$ARGS" >> "${STUB_CALL_LOG:?}"
if [[ "$ARGS" == *"--json headRefOid"* ]]; then echo "${STUB_SHA:?}"; exit 0; fi
if [[ "$ARGS" == *"--json body"* ]]; then printf 'Gate 1: PASS\nGate 2: PASS\nCloses D#4200\n'; exit 0; fi
if [[ "$ARGS" == *"--json labels"* ]]; then echo "code-review-passed"; exit 0; fi
if [[ "$ARGS" == *"/timeline"* ]]; then printf '2026-01-01T00:00:00Z\tlabeled\tcode-review-passed\t1\n'; exit 0; fi
if [[ "$ARGS" == *"--json headRefName"* ]]; then echo "add-thing"; exit 0; fi
if [[ "$ARGS" == *"--json mergeable"* ]]; then echo "MERGEABLE|CLEAN"; exit 0; fi
if [[ "$ARGS" == *"--json baseRefName"* ]]; then echo "main"; exit 0; fi
if [[ "$ARGS" == *"--json files,changedFiles"* ]]; then echo '{"files":[],"changedFiles":0}'; exit 0; fi
if [[ "$ARGS" == *"graphql"* ]]; then echo "D_kwDOFake"; exit 0; fi
if [[ "$ARGS" == *"pr diff"* ]]; then echo "README.md"; exit 0; fi
if [[ "$ARGS" == *"/pulls/77/files"* ]]; then echo "F:README.md"; exit 0; fi
if [[ "$ARGS" == *"check-runs"* ]]; then printf '%s' '[{"name":"tui","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""},{"name":"dashboard","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""},{"name":"ts-backend","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""},{"name":"backend (import-smoke)","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""},{"name":"preflight (always-on gates)","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""},{"name":"publish denylist","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""},{"name":"PR link policy","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""},{"name":"PR mutation evidence","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""},{"name":"bootstrap-suite (loop-bootstrap)","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""},{"name":"install-layouts (both layouts)","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""},{"name":"open-source export audit","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""}]'; exit 0; fi
if [[ "$ARGS" == *"pr merge"* ]]; then echo "MERGE-CALLED: $ARGS"; exit 0; fi
echo "{}"; exit 0
EOF
chmod +x "$BIN/gh"
REAL_PY="$(command -v python3)"
cat > "$BIN/python3" <<PYEOF
#!/usr/bin/env bash
if [[ "\$1" == *external_intake_gate.py* && "\$2" == "security-required" ]]; then echo false; exit 1; fi
exec "$REAL_PY" "\$@"
PYEOF
chmod +x "$BIN/python3"

# copy_engine <dest-engine-dir>
copy_engine() {
  local e="$1"
  mkdir -p "$e/scripts/lib" "$e/scripts/ci"
  cp "$REPO_ROOT"/scripts/lib/*.sh "$REPO_ROOT"/scripts/lib/*.py "$e/scripts/lib/"
  cp "$REPO_ROOT/scripts/merge-and-hook.sh" "$REPO_ROOT/scripts/gate1-invoke.sh" \
     "$REPO_ROOT/scripts/check-pr-dashboard-touched.sh" "$e/scripts/"
  cp "$REPO_ROOT/scripts/ci/gate1-routing-ledger.json" "$e/scripts/ci/"
  cat > "$e/scripts/gate1-verify-containment.sh" <<'EOF'
#!/usr/bin/env bash
echo "gate1_probe gh-credential=NOT-DENIED"
echo "gate1_probe state-dir=NOT-DENIED"
echo "gate1_probe operator-checkout-write=NOT-DENIED"
echo "gate1_probe network=NOT-DENIED"
echo "gate1_containment_verdict=UNCONTAINED"
EOF
  cat > "$e/scripts/run-pr-tests.sh" <<'EOF'
#!/usr/bin/env bash
shift; M=""
while [ $# -gt 0 ]; do case "$1" in --manifest-out) M="$2"; shift 2;; *) shift;; esac; done
[ -n "$M" ] && echo '{"routing":[],"tests_run":[],"partial":false,"measured_tree":{}}' > "$M"
exit 0
EOF
  cat > "$e/scripts/post-merge-hook.sh" <<'EOF'
#!/usr/bin/env bash
echo "stub post-merge-hook ran"
EOF
  chmod +x "$e"/scripts/*.sh
}

# build_project <layout> -> prints project dir. config.json has NO repo key;
# the slug is only in project.json, as on a cloud install.
build_project() {
  local layout="$1" p="$WORK/proj-l$1" engine
  mkdir -p "$p/.autonomous-team" "$p/state"
  git init -q "$p"
  printf '{"project_mode":"existing"}' > "$p/.autonomous-team/config.json"
  printf '{"repo":"%s","state_dir":"%s"}' "$SLUG" "$p/state" > "$p/.autonomous-team/project.json"
  if [[ "$layout" == 2 ]]; then
    engine="$p/.fulcrumaxe/engine"
    printf '{"layout":2}' > "$p/.autonomous-team/engine-install.json"
  else
    engine="$p"
  fi
  copy_engine "$engine"
  echo "$p"
}

run_flow() {
  local layout="$1" p engine
  p="$(build_project "$layout")"
  if [[ "$layout" == 2 ]]; then engine="$p/.fulcrumaxe/engine"; else engine="$p"; fi
  echo "Layout $layout"

  # repo resolution, from the engine's own copy of the library
  local got
  got="$(cd "$p" && env -u AUTONOMOUS_TEAM_REPO bash -c "source '$engine/scripts/lib/repo-resolve.sh'; _resolve_repo" 2>&1)"
  [[ "$got" == "$SLUG" ]] && pass "layout $layout: _resolve_repo reads the project's project.json" \
    || fail "layout $layout: _resolve_repo gave '$got'"

  # project config.json "repo" wins over project.json
  printf '{"repo":"cfg-owner/from-config"}' > "$p/.autonomous-team/config.json"
  got="$(cd "$p" && env -u AUTONOMOUS_TEAM_REPO bash -c "source '$engine/scripts/lib/repo-resolve.sh'; _resolve_repo" 2>&1)"
  [[ "$got" == "cfg-owner/from-config" ]] && pass "layout $layout: project config.json repo wins" \
    || fail "layout $layout: config.json precedence gave '$got'"
  printf '{"project_mode":"existing"}' > "$p/.autonomous-team/config.json"

  # env var is the last resort
  rm -f "$p/.autonomous-team/project.json"
  got="$(cd "$p" && AUTONOMOUS_TEAM_REPO=env-owner/from-env bash -c "source '$engine/scripts/lib/repo-resolve.sh'; _resolve_repo" 2>&1)"
  [[ "$got" == "env-owner/from-env" ]] && pass "layout $layout: env var is the fallback" \
    || fail "layout $layout: env fallback gave '$got'"
  printf '{"repo":"%s","state_dir":"%s"}' "$SLUG" "$p/state" > "$p/.autonomous-team/project.json"

  # gate1-invoke writes a receipt under the project's state_dir
  : > "$CALL_LOG"
  local out rc=0
  out="$(cd "$p" && env -u AUTONOMOUS_TEAM_REPO -u AUTONOMOUS_TEAM_STATE_DIR -u FX_PROJECT_ROOT -u FX_LAYOUT \
    PATH="$BIN:$PATH" STUB_CALL_LOG="$CALL_LOG" STUB_SHA="$SHA" \
    bash "$engine/scripts/gate1-invoke.sh" --pr 77 --tree "$HEAD_TREE" --pr-head-sha "$SHA" 2>&1)" || rc=$?
  [[ "$rc" -eq 0 ]] && pass "layout $layout: gate1-invoke exits 0" || { fail "layout $layout: gate1-invoke rc=$rc"; echo "$out" | tail -8; }
  local receipt="$p/state/gate1-receipts/${SLUG//\//__}/77-$SHA.json"
  [[ -f "$receipt" ]] && pass "layout $layout: receipt written under project.json state_dir" \
    || { fail "layout $layout: no receipt at $receipt"; echo "$out" | tail -8; }

  # merge-and-hook finds that receipt and merges
  : > "$CALL_LOG"
  rc=0
  out="$(cd "$p" && env -u AUTONOMOUS_TEAM_REPO -u AUTONOMOUS_TEAM_STATE_DIR -u FX_PROJECT_ROOT -u FX_LAYOUT \
    PATH="$BIN:$PATH" STUB_CALL_LOG="$CALL_LOG" STUB_SHA="$SHA" \
    AUTONOMOUS_TEAM_LOG_FILE="$p/state/team.log" MERGE_AND_HOOK_LOG_DIR="$p/state" \
    MERGE_GATE_TEST_MODE=1 FX_TEST_GH="$BIN/gh" \
    CI_STATUS_TEST_MODE=1 CI_KILL_SWITCH_OVERRIDE=HTTP_404 CI_ENGINE_REPOS_EXTRA="$SLUG" \
    CI_STATUS_TEST_AUDIT_FILE="$p/state/audit.jsonl" CI_MERGE_PROBE_ATTEMPTS=1 CI_MERGE_PROBE_INTERVAL=0 \
    PR_DEPENDENTS_TEST_MODE=1 PR_DEP_HEADREF_77=add-thing PR_DEP_OPEN_LIST_JSON='[]' \
    PR_PLANE_RESOLVE_OVERRIDE_NAME=discussion PR_PLANE_RESOLVE_OVERRIDE_REPO="$SLUG" \
    bash "$engine/scripts/merge-and-hook.sh" --pr 77 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 ]] && grep -q 'pr merge' "$CALL_LOG"; then
    pass "layout $layout: merge-and-hook accepts the receipt gate1-invoke wrote and merges"
  else
    fail "layout $layout: merge-and-hook rc=$rc"; echo "$out" | tail -12
  fi

  # no receipt -> refused (the gate is real, not bypassed by the fix)
  rm -f "$receipt"
  : > "$CALL_LOG"
  rc=0
  out="$(cd "$p" && env -u AUTONOMOUS_TEAM_REPO -u AUTONOMOUS_TEAM_STATE_DIR -u FX_PROJECT_ROOT -u FX_LAYOUT \
    PATH="$BIN:$PATH" STUB_CALL_LOG="$CALL_LOG" STUB_SHA="$SHA" \
    AUTONOMOUS_TEAM_LOG_FILE="$p/state/team.log" MERGE_AND_HOOK_LOG_DIR="$p/state" \
    MERGE_GATE_TEST_MODE=1 FX_TEST_GH="$BIN/gh" \
    CI_STATUS_TEST_MODE=1 CI_KILL_SWITCH_OVERRIDE=HTTP_404 CI_ENGINE_REPOS_EXTRA="$SLUG" \
    CI_STATUS_TEST_AUDIT_FILE="$p/state/audit.jsonl" CI_MERGE_PROBE_ATTEMPTS=1 CI_MERGE_PROBE_INTERVAL=0 \
    PR_DEPENDENTS_TEST_MODE=1 PR_DEP_HEADREF_77=add-thing PR_DEP_OPEN_LIST_JSON='[]' \
    PR_PLANE_RESOLVE_OVERRIDE_NAME=discussion PR_PLANE_RESOLVE_OVERRIDE_REPO="$SLUG" \
    bash "$engine/scripts/merge-and-hook.sh" --pr 77 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]] && ! grep -q 'pr merge' "$CALL_LOG" && grep -q 'Two-Gate check FAILED' <<<"$out"; then
    pass "layout $layout: without a receipt merge-and-hook still refuses"
  else
    fail "layout $layout: merged without a receipt (rc=$rc)"
  fi
}

# A relative state_dir is refused by state-dir.sh. The writer, the merge
# wrapper and the standalone reader must all refuse (no receipt, no merge),
# never fall back to a default dir.
run_relative_state_dir() {
  local p engine out rc=0
  p="$(build_project 2)"; engine="$p/.fulcrumaxe/engine"
  printf '{"repo":"%s","state_dir":"relative/state"}' "$SLUG" > "$p/.autonomous-team/project.json"
  echo "Relative state_dir refusal (layout 2)"
  : > "$CALL_LOG"
  out="$(cd "$p" && env -u AUTONOMOUS_TEAM_REPO -u AUTONOMOUS_TEAM_STATE_DIR -u FX_PROJECT_ROOT -u FX_LAYOUT \
    PATH="$BIN:$PATH" STUB_CALL_LOG="$CALL_LOG" STUB_SHA="$SHA" \
    bash "$engine/scripts/gate1-invoke.sh" --pr 77 --tree "$HEAD_TREE" --pr-head-sha "$SHA" 2>&1)" || rc=$?
  [[ "$rc" -ne 0 ]] && pass "gate1-invoke refuses a relative state_dir" || fail "gate1-invoke rc=0 with relative state_dir"
  if [[ -z "$(find "$p" "$HOME" -name '77-*.json' 2>/dev/null)" ]]; then
    pass "gate1-invoke wrote no receipt anywhere"
  else
    fail "a receipt was written despite the refusal"
  fi
  : > "$CALL_LOG"; rc=0
  out="$(cd "$p" && env -u AUTONOMOUS_TEAM_REPO -u AUTONOMOUS_TEAM_STATE_DIR -u FX_PROJECT_ROOT -u FX_LAYOUT \
    PATH="$BIN:$PATH" STUB_CALL_LOG="$CALL_LOG" STUB_SHA="$SHA" \
    AUTONOMOUS_TEAM_LOG_FILE="$WORK/team.log" MERGE_AND_HOOK_LOG_DIR="$WORK" \
    MERGE_GATE_TEST_MODE=1 FX_TEST_GH="$BIN/gh" \
    CI_STATUS_TEST_MODE=1 CI_KILL_SWITCH_OVERRIDE=HTTP_404 CI_ENGINE_REPOS_EXTRA="$SLUG" \
    CI_STATUS_TEST_AUDIT_FILE="$WORK/audit.jsonl" CI_MERGE_PROBE_ATTEMPTS=1 CI_MERGE_PROBE_INTERVAL=0 \
    PR_DEPENDENTS_TEST_MODE=1 PR_DEP_HEADREF_77=add-thing PR_DEP_OPEN_LIST_JSON='[]' \
    PR_PLANE_RESOLVE_OVERRIDE_NAME=discussion PR_PLANE_RESOLVE_OVERRIDE_REPO="$SLUG" \
    bash "$engine/scripts/merge-and-hook.sh" --pr 77 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]] && ! grep -q 'pr merge' "$CALL_LOG"; then
    pass "merge-and-hook refuses a relative state_dir and does not merge"
  else
    fail "merge-and-hook rc=$rc with relative state_dir"
  fi
  out="$(cd "$p" && env -u AUTONOMOUS_TEAM_REPO -u AUTONOMOUS_TEAM_STATE_DIR -u GATE1_RECEIPT_STATE_DIR \
    STEP5_TEST_MODE=1 GATE1_RECEIPT_HEAD_SHA_77="$SHA" GATE1_RECEIPT_PR_BODY_77='Gate 1: PASS' \
    bash -c "source '$engine/scripts/lib/gate1-receipt-check.sh'; gate1_receipt_check 77 '$SLUG'; echo \"rc=\$? reason=\$GATE1_RECEIPT_CHECK_REASON\"" 2>&1)" || true
  if grep -q 'rc=1' <<<"$out" && grep -q 'state-dir.sh refused' <<<"$out"; then
    pass "standalone reader fails closed when state-dir.sh refuses"
  else
    fail "reader did not fail closed: $out"
  fi
}

# The reader's own state-dir.sh source must matter. A receipt-shaped file sits
# under the project's state_dir; the reader run alone (nothing pre-exported by
# merge-and-hook) finds it, and the same reader with its source removed does not.
read_with() {
  local p="$1" lib="$2"
  (cd "$p" && env -u AUTONOMOUS_TEAM_REPO -u AUTONOMOUS_TEAM_STATE_DIR -u GATE1_RECEIPT_STATE_DIR \
    STEP5_TEST_MODE=1 GATE1_RECEIPT_HEAD_SHA_77="$SHA" GATE1_RECEIPT_PR_BODY_77='Gate 1: PASS' \
    bash -c "source '$lib'; gate1_receipt_check 77 '$SLUG'; echo \"reason=\$GATE1_RECEIPT_CHECK_REASON\"" 2>&1)
}
run_reader_alone() {
  local p engine out receipt mut
  p="$(build_project 2)"; engine="$p/.fulcrumaxe/engine"
  echo "Reader sources state-dir.sh itself (layout 2)"
  receipt="$p/state/gate1-receipts/${SLUG//\//__}/77-$SHA.json"
  mkdir -p "$(dirname "$receipt")"
  echo '{"not":"a real receipt"}' > "$receipt"
  out="$(read_with "$p" "$engine/scripts/lib/gate1-receipt-check.sh")"
  if grep -q 'receipt absent' <<<"$out"; then fail "reader did not find the receipt under project state_dir: $out"
  else pass "reader finds the receipt under the project's state_dir with nothing pre-exported"; fi
  mut="$engine/scripts/lib/gate1-receipt-check-mut.sh"
  sed 's#source .*state-dir.sh" || return 1#:#' "$engine/scripts/lib/gate1-receipt-check.sh" > "$mut"
  if cmp -s "$mut" "$engine/scripts/lib/gate1-receipt-check.sh"; then
    fail "mutation did not change the reader (test is stale)"
  else
    out="$(read_with "$p" "$mut")"
    if grep -q 'receipt absent' <<<"$out"; then
      pass "reader without its state-dir.sh source misses the receipt (test is sensitive to it)"
    else
      fail "removing the reader's source went unnoticed: $out"
    fi
  fi
  rm -f "$mut"
}

run_flow 2
run_flow 1
run_relative_state_dir
run_reader_alone

echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
