#!/usr/bin/env bash
# tests/test_spawn_agent_includes_template_body.sh — verify spawn-agent.sh injects .tmpl bodies.
#
# HARD RULE: NEVER invoke claude, claude -p, _start_loop_run, or /loop here.
# Tests use synthetic inputs and stub pre-spawn-check.sh — no real API calls.
#
# What is tested (ACs 1–3 from D#663):
#   AC1. executor prompt contains "## Bash discipline"
#   AC2. Same for each of the 8 Bash-using roles
#   AC3. A role with no .tmpl file produces no spurious "## Bash discipline"
#        (quality-sweep and feedback-scanner have no .tmpl — use one of those)
#
# D#1985: this suite spawns real spawn-agent.sh processes. On a busy host the
# spawn is refused by the fleet concurrency cap (scripts/spawn-agent.sh:245) —
# unrelated to anything this file is supposed to test — and every check below
# used to swallow that refusal's stderr and report it as a missing-string
# content failure, indistinguishable from a real regression. Two fixes:
#   1. Pass --override-cap on every spawn (below) — this suite never
#      registers a fleet slot (--no-register) and never spawns a real agent,
#      so it has nothing to bypass but the read-only pre-check itself.
#   2. Capture stderr instead of discarding it, and check the exit code
#      before asserting on prompt content — a refusal now reports as a
#      refusal, with the reason, not as a missing string. This also closes a
#      second bug AC3 had on its own: an absence check ("Bash discipline" is
#      NOT present) passes vacuously when a spawn is refused and produces no
#      output at all, so AC3 needs the same exit-code check as AC1/AC2 even
#      though its content assertion runs the opposite direction.
#
# D#2164: two more fixture gaps, on top of D#1985's:
#   1. --pr 999 makes every BASH_ROLES spawn go through spawn-agent.sh's PR
#      plane resolution (D#2563, scripts/lib/pr-plane.sh), which this suite's
#      scratch scripts/ dir never staged — sourcing it failed with "No such
#      file or directory", `pr_plane_resolve` read as "command not found",
#      and every single role hard-blocked on "could not resolve which plane
#      PR #999 lives on", not just the two named below. Fix: stage the file
#      and use its documented PR_PLANE_RESOLVE_OVERRIDE_NAME/_REPO test hatch
#      (see scripts/lib/pr-plane.sh's header) instead of teaching this stub's
#      `gh` to answer a plane probe.
#   2. The executor role alone also reads the Discussion body via
#      fx_engine/discussion_cache.py's GraphQL fetch (external_docs marker
#      gate, spawn-agent.sh section 0b) — unrelated to the PM-gate this
#      suite already bypasses with SPAWN_AGENT_ALLOW_NO_SPEC=1, which that
#      gate deliberately does not read. The `gh` stub answered only the
#      /pulls/ shape, so this fetch always failed; discussion_cache.py then
#      fell back to a stale cached row instead of failing outright, so the
#      gate read that stale body as unverifiable and refused with "could not
#      get a live read of Discussion #999". Fix: answer the graphql shape
#      with a body that carries no MISSING_EXTERNAL_DOCS marker, so the fetch
#      succeeds outright and the stale-fallback path is never reached.
#
#   Fix round 1: this suite left AUTONOMOUS_TEAM_STATE_DIR unset, so
#   discussion_cache.py resolved its sqlite store to the real
#   ~/.autonomous-forever-state/discussion_cache.db — the same file every
#   other agent reads and writes, and #999 is not a throwaway number, it's a
#   real DONE discussion. Every run of this suite was upserting a synthetic
#   body into that live row (CLAUDE.md's "AUTONOMOUS_TEAM_STATE_DIR in
#   tests — export it, always", D#2283). Fixed by exporting a scratch
#   AUTONOMOUS_TEAM_STATE_DIR before any spawn. That alone would make the
#   item-2 mutation check (reverting the graphql stub) stop reproducing
#   "only a stale cached body is available" — with no prior row in a fresh
#   scratch db, a failed fetch reads as "empty", not "stale_fallback", and
#   the external-docs gate just no-ops instead of blocking. So this also
#   seeds one synthetic stale row for #999 directly into the scratch db,
#   giving `_get_record`'s stale_fallback branch something to fall back to
#   without ever touching the real cache.
#
# Usage:
#   bash tests/test_spawn_agent_includes_template_body.sh
#
# Exits 0 if all tests pass, non-zero otherwise.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SPAWN_SCRIPT="$REPO_ROOT/scripts/spawn-agent.sh"

PASS=0
FAIL=0
ERRORS=()

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1 — $2"; FAIL=$((FAIL + 1)); ERRORS+=("$1: $2"); }

# ── Setup ─────────────────────────────────────────────────────────────────────

TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT

# Fix round 1 (D#2164): keep discussion_cache.py's sqlite store inside
# $TEST_DIR so the synthetic Discussion #999 body the `gh` stub answers with
# (below) can never land in the real
# ~/.autonomous-forever-state/discussion_cache.db. Cleaned up by the trap
# above along with everything else in $TEST_DIR.
export AUTONOMOUS_TEAM_STATE_DIR="$TEST_DIR/state"

# Seed a stale row for #999 into the (now scratch) discussion_cache.db, using
# the module's own connection/write helpers rather than hand-rolled SQL, so
# this stays correct if the schema ever changes. This is what lets the
# item-2 mutation check (revert the `gh` graphql answer below, re-run) keep
# reproducing "only a stale cached body is available" — discussion_cache.py's
# stale_fallback path needs a pre-existing row to fall back to, and with
# AUTONOMOUS_TEAM_STATE_DIR isolated above there is otherwise no row at all.
mkdir -p "$TEST_DIR/project/.autonomous-team"
printf '{"repo": "acme/widget"}' > "$TEST_DIR/project/.autonomous-team/config.json"
export AUTONOMOUS_TEAM_REPO_ROOT="$TEST_DIR/project"

python3 -c "
import sys
sys.path.insert(0, '$REPO_ROOT')
from fx_engine import discussion_cache as dc
con = dc._conn()
dc._cache_row(con, {
    'number': 999,
    'body': 'seed row for D#2164 fixture isolation — not a live Discussion body',
    'title': 'scratch seed',
    'labels': [],
    'updated_at': '2020-01-01T00:00:00Z',
})
con.commit()
con.close()
"

SCRIPTS_DIR="$TEST_DIR/scripts"
mkdir -p "$SCRIPTS_DIR"

# Stub rotate-team-log.sh
cat > "$SCRIPTS_DIR/rotate-team-log.sh" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$SCRIPTS_DIR/rotate-team-log.sh"

# Stub pre-spawn-check.sh — always allows, returns minimal JSON
cat > "$SCRIPTS_DIR/pre-spawn-check.sh" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
  if [[ "${PREV:-}" == "--event-id" ]]; then EVID="$arg"; fi
  PREV="$arg"
done
echo "hook_event_id=${EVID:-test-event}"
cat <<JSON
{
  "allowed": true,
  "persona_voice": "",
  "working_principles": "",
  "self_observe_gate": "",
  "gate_context": {"gates": {}}
}
JSON
STUB
chmod +x "$SCRIPTS_DIR/pre-spawn-check.sh"

# Stub gh to avoid real network calls (PM-gate check reads Discussion body).
# D#1788: spawn-agent.sh's PR-branch resolution runs `gh api repos/.../pulls/<N>
# --jq '[.head.sha, .head.ref] | @tsv'` whenever --pr is given (below). Answer
# that one shape with a fake sha+branch pair so pr_number/pr_url/pr_branch all
# resolve non-empty for the PR-scoped roles in BASH_ROLES — otherwise the
# unconditional `exit 0` (no stdout) reads as a gh api failure and hard-blocks
# docs-writer/runbook-writer (round 3's pr_branch fix). Everything else stays
# a no-op success.
#
# D#2164: also answer `gh api graphql ...` — fx_engine/discussion_cache.py's
# GraphQL Discussion-body read, used by the executor role's external_docs
# marker gate (spawn-agent.sh section 0b). A body with no MISSING_EXTERNAL_DOCS
# marker clears that gate.
cat > "$TEST_DIR/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "api" ]]; then
  if [[ "$2" == "graphql" ]]; then
    cat <<'JSON'
{"data":{"repository":{"discussion":{"title":"test discussion","body":"<!-- STATUS:SPEC_READY SINCE:2026-01-01T00:00:00Z -->\n\nplanned_prs: 1\n","updatedAt":"2026-01-01T00:00:00Z","labels":{"nodes":[]}}}}}
JSON
    exit 0
  fi
  for arg in "$@"; do
    if [[ "$arg" == *"/pulls/"* ]]; then
      printf 'deadbeef\tfeature/test-branch\n'
      exit 0
    fi
  done
fi
exit 0
STUB
chmod +x "$TEST_DIR/gh"

# Stub agent_run_tracker.py (non-fatal, but avoids DuckDB writes in tests)
cat > "$TEST_DIR/agent_run_tracker_stub.py" <<'STUB'
import sys; sys.exit(0)
STUB

# Copy spawn-agent.sh into temp scripts dir so SCRIPT_DIR resolves to SCRIPTS_DIR
cp "$SPAWN_SCRIPT" "$SCRIPTS_DIR/spawn-agent.sh"
SPAWN_COPY="$SCRIPTS_DIR/spawn-agent.sh"

# D#2164: stage pr-plane.sh (D#2563) alongside it — --pr below routes every
# BASH_ROLES spawn through `source .../lib/pr-plane.sh` and a call to the
# `pr_plane_resolve` it defines; without the file present, that source fails
# and every spawn hard-blocks before reaching template injection, regardless
# of role. Its own repo-resolve.sh dependency is deliberately left unstaged,
# same as the three siblings noted below: PR_PLANE_RESOLVE_OVERRIDE_NAME/_REPO
# (exported in run_spawn, below) short-circuits pr_plane_resolve before it
# ever needs a resolved repo, so the resulting "No such file or directory"
# noise from that inner source is harmless.
mkdir -p "$SCRIPTS_DIR/lib"
cp "$REPO_ROOT/scripts/lib/pr-plane.sh" "$SCRIPTS_DIR/lib/pr-plane.sh"
cp "$REPO_ROOT/scripts/lib/fx-paths.sh" "$REPO_ROOT/scripts/lib/project-root.sh" "$SCRIPTS_DIR/lib/"

# Patch copy to accept REPO_ROOT override via env var. Best-effort, and the
# stderr this discards carries nothing this suite needs: verified directly
# (swapped this sed's pattern for one that can never match, i.e. forced the
# patch to be a no-op, then re-ran every check below against the real repo)
# that whether the patch takes or not, AC1/AC2/AC3 produce byte-identical
# PASS/FAIL results. That's because the "## Bash discipline" content comes
# from fx_engine/prompt_builder.py and fx_engine/spawn_payload.py, which derive
# their own repo root from `Path(__file__)` at import time — not from the
# PYTHONPATH="$REPO_ROOT" this patch controls — so a stale REPO_ROOT here
# never reaches the template content these ACs check. The other code paths
# that do read the unpatched (wrong) REPO_ROOT — the fleet-cap read and the
# agent_run_tracker DB registration — are both unreachable from this suite,
# which always passes --no-register and --override-cap.
sed -i 's|REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"|REPO_ROOT="${REPO_ROOT:-$(cd "$SCRIPT_DIR/.." \&\& pwd)}"|' \
  "$SPAWN_COPY" 2>/dev/null || true

# Helper: run spawn-agent.sh for a given role, capturing stdout and stderr
# separately, plus the exit code. Sets LAST_STDOUT / LAST_STDERR / LAST_RC —
# never discards stderr, so a refusal (concurrency cap, pre-spawn-check,
# anything else spawn-agent.sh can fail on) is diagnosable instead of
# silently indistinguishable from "the template lost its content".
#
# --override-cap: this suite is a pure prompt-rendering smoke test — it
# passes --no-register (below) so it never registers a fleet slot and never
# spawns a real agent — so the concurrency cap has nothing of this suite's
# to protect against, and bypassing it here does not touch the live gate
# other callers rely on (scripts/spawn-agent.sh:245 is unchanged).
#
# PR_PLANE_RESOLVE_OVERRIDE_NAME/_REPO (D#2164): pr-plane.sh's own documented
# test hatch (see its header) for "the plane resolver returned this, full
# stop" — used here so --pr 999 never needs a real `gh` probe of either
# plane to resolve.
run_spawn() {
  local role="$1"; shift
  local err_file
  err_file=$(mktemp)
  LAST_STDOUT=$(
    REPO_ROOT="$REPO_ROOT" \
    PATH="$TEST_DIR:$PATH" \
    SPAWN_AGENT_ALLOW_NO_SPEC=1 \
    PR_PLANE_RESOLVE_OVERRIDE_NAME="code" \
    PR_PLANE_RESOLVE_OVERRIDE_REPO="test-org/test-repo" \
      bash "$SPAWN_COPY" \
        --role "$role" \
        --discussion 999 \
        --task-prompt "test" \
        --no-register \
        --override-cap \
        "$@" \
        2>"$err_file"
  )
  LAST_RC=$?
  LAST_STDERR=$(cat "$err_file")
  rm -f "$err_file"
}

# D#1788: always pass --pr — 5 of the 8 BASH_ROLES below (code-reviewer,
# security-reviewer, docs-writer, runbook-writer, release-manager) reference
# {{pr_number}} and now hard-fail without one. Harmless for the other 3
# (executor, project-manager, incident-commander), whose templates never
# reference it.
spawn_role() {
  local role="$1"
  run_spawn "$role" --pr 999
}

# Assert the spawn actually ran before asserting anything about its output.
# A refused spawn (exit != 0, or exit 0 with empty stdout) is reported as
# exactly that — with the captured stderr — rather than being fed into a
# content check that can only produce a misleading "expected X — not found".
# Returns 1 (and records a FAIL) when the spawn did not produce usable
# output; callers must skip their content assertion in that case.
assert_spawned_ok() {
  local label="$1"
  if [[ "$LAST_RC" -ne 0 ]]; then
    local reason="${LAST_STDERR:-(no stderr captured)}"
    fail "$label spawn" "spawn-agent.sh exited $LAST_RC (refused — not a content regression). stderr: $reason"
    return 1
  fi
  if [[ -z "$LAST_STDOUT" ]]; then
    fail "$label spawn" "spawn-agent.sh exited 0 but produced no stdout — cannot assert on prompt content"
    return 1
  fi
  return 0
}

# ── AC1: executor prompt contains "## Bash discipline" ───────────────────────

echo ""
echo "AC1: executor prompt contains '## Bash discipline'"

spawn_role executor

if assert_spawned_ok "executor"; then
  if echo "$LAST_STDOUT" | grep -qF "## Bash discipline"; then
    pass "executor prompt contains '## Bash discipline'"
  else
    fail "executor prompt" "expected '## Bash discipline' — not found"
  fi
fi

# ── AC2: all 8 Bash-using roles ───────────────────────────────────────────────

echo ""
echo "AC2: all 8 Bash-using roles produce prompts with '## Bash discipline'"

# These are the roles that received ## Bash discipline in PR #660 and are in KNOWN_ROLES.
# browser-tester, run-analyst, and others have extra template vars that require callers
# to pass them; they are NOT in spawn_templates.KNOWN_ROLES so are silently skipped.
#
# D#2164: impl-coordinator dropped from this list — it is a retired role (no
# .claude/agents/impl-coordinator.md card; commit 415c8c0d / D#899 retired it,
# reconfirmed by D#2195's tests/test_no_dead_role_refs.py, which asserts zero
# "impl-coordinator" references anywhere an agent reads from, and by memory
# feedback_no_impl_coordinator.md — Team Lead orchestrates executor +
# code-reviewer directly). Creating fx_engine/spawn_templates/impl-coordinator.tmpl
# just to make this assertion pass would fabricate a role that test actively
# guards against.
BASH_ROLES=(
  executor
  code-reviewer
  security-reviewer
  project-manager
  docs-writer
  incident-commander
  runbook-writer
  release-manager
)

for role in "${BASH_ROLES[@]}"; do
  spawn_role "$role"
  if assert_spawned_ok "$role"; then
    if echo "$LAST_STDOUT" | grep -qF "## Bash discipline"; then
      pass "$role prompt contains '## Bash discipline'"
    else
      fail "$role prompt" "expected '## Bash discipline' — not found"
    fi
  fi
done

# ── AC3: role without a .tmpl file does not inject spurious content ───────────

echo ""
echo "AC3: role with no .tmpl file does not inject '## Bash discipline'"

# quality-sweep and feedback-scanner are spawnable roles with no .tmpl file.
# We verify with a role that is accepted by spawn-agent.sh but has no .tmpl.
# Use researcher — it has a .tmpl (so skip it) — use mission-analyst instead
# which has a .tmpl too. Check what roles have no .tmpl:
#   ls fx_engine/spawn_templates/*.tmpl → the list above; all specialist roles
#   quality-sweep, feedback-scanner, visual-verifier have no .tmpl.
# spawn-agent.sh has no role allowlist, so any --role value passes.
NO_TMPL_ROLE="quality-sweep"

# Override the pm-gate check for non-impl roles (quality-sweep is not in the executor case)
run_spawn "$NO_TMPL_ROLE"

# This spawn must still succeed — "no .tmpl file" is not "refused". If we
# skipped this check, a refused spawn (empty stdout) would make the absence
# assertion below pass vacuously and hide the exact same false-regression
# failure mode AC1/AC2 have, just inverted.
if assert_spawned_ok "$NO_TMPL_ROLE"; then
  if echo "$LAST_STDOUT" | grep -qF "## Bash discipline"; then
    fail "$NO_TMPL_ROLE prompt" "expected NO '## Bash discipline' — found spurious injection"
  else
    pass "$NO_TMPL_ROLE prompt has no spurious '## Bash discipline'"
  fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -gt 0 ]]; then
  echo ""
  echo "Failures:"
  for e in "${ERRORS[@]}"; do
    echo "  - $e"
  done
  exit 1
fi
exit 0
