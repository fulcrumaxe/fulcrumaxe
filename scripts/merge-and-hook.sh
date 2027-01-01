#!/usr/bin/env bash
# scripts/merge-and-hook.sh — Team Lead merge wrapper.
#
# Usage: bash scripts/merge-and-hook.sh --pr <PR_NUMBER> [--discussion <DISC_NUMBER>]
#                                        [--force-no-two-gate [--bypass-reason <text>]]
#                                        [--force-no-ci [--bypass-reason <text>]]
#                                        [--force-no-browser-test --bypass-reason <text>]
#                                        [--plane code|discussion] [--check-only]
#
# --check-only runs every gate below exactly as before a merge, then stops: no
# merge, no branch deleted, no post-merge hook, no audit row, nothing written on
# GitHub. stdout is one JSON line saying what each gate said for the head it
# checked (scripts/lib/merge-check-only.sh); everything else goes to stderr.
# Exit 0 only if it says "ok": true.
#
# 00. Resolves which repo plane --pr's number lives on (D#2563): --plane pins
#    it explicitly; omitted means probe both planes (see
#    scripts/lib/pr-plane.sh) — exactly one match wins, both or neither is a
#    refusal. Every PR-side call below (every gate, the CI check, the merge
#    itself) uses the resolved slug, `_PR_REPO`. The resolved plane is passed
#    to post-merge-hook.sh via `--plane` in HOOK_ARGS so it never re-probes.
# 00b. Product-PR refusal (D#6 S2-OWN): a discussion-plane PR whose head branch
#    starts with fx/ is a product-pipeline PR, and the owner merges it by hand.
#    Refused before any other gate, exit 1, no merge call, no override flag.
# 0-. Merge-gate label check (D#2455): refuses a PR carrying any label from the
#    shared NACK set, or missing any label from the shared required-pass set —
#    both read from scripts/lib/merge-gate-labels.sh, the same arrays
#    loop-phased-step5.sh drives, so the two paths cannot answer differently.
#    Nine labels gated the loop path and none of them gated this one. First of
#    all the gates: one API call, no diff, no override flag. The refusal names
#    the label that caused it.
# 0-b. Pass-label freshness check (D#2462): a required pass label (e.g.
#    code-review-passed) applied to one head SHA is refused if the issue
#    timeline shows a later head_ref_force_pushed / committed / base_ref_*
#    event — i.e. the label predates the current head. Fails CLOSED if the
#    timeline cannot be read or the label has no recorded event, unlike the
#    loop's own (deliberately fail-open) equivalent check. No override flag.
# 0. Browser-test gate (D#2332): a PR that touches dashboard/ must carry
#    browser-test-passed. The loop auto-merge path has enforced this at its
#    merging phase for a while; this path did not, so a five-file dashboard PR
#    reached main carrying exactly one label. Same gate now, deriving
#    "touches the dashboard" from the same check-pr-dashboard-touched.sh the
#    loop calls, so the two cannot drift into two answers.
#    --force-no-browser-test bypasses it but REQUIRES a non-empty
#    --bypass-reason and writes an audit row (kind:
#    manual_merge_browser_test_bypass). This runs first, before any other
#    gate's side effects and long before the CI wait below, so a refusal
#    costs two API calls and leaves nothing behind.
# 1. Checks that the PR body contains Two-Gate markers (Gate 1 + Gate 2).
#    Abort with exit 1 if markers are absent.
#    --force-no-two-gate bypasses the check but logs loudly + writes an audit row.
# 1b. Mergeability probe (D#2339): a PR GitHub already reports as CONFLICTING
#    is refused here, in one API call, instead of at the far end of the CI
#    wait below. A conflicting branch registers no check-runs at all, so that
#    wait always ran to its full CI_MAX_WAIT_SECONDS and then blamed slow CI
#    for a branch that could never have merged. No --force flag: GitHub
#    refuses a conflicting merge regardless, so an override buys nothing but
#    the timeout back. UNKNOWN (mergeability is computed asynchronously) is
#    not a refusal — it falls through, and the CI gate re-probes on timeout.
# 2. CI-status gate (D#1614): blocks the merge unless every required GitHub
#    Actions check-run (tui, dashboard, ts-backend, backend (import-smoke)) is
#    present and green on the current head. --force-no-ci bypasses this but
#    logs loudly + writes an audit row (kind: manual_merge_ci_bypass), and
#    now REQUIRES a non-empty --bypass-reason. The gate runs before the
#    bypass is applied, so that row records the head SHA and failing checks
#    that were actually overridden instead of three empty strings.
#    When the repo variable CI_DISABLED is 'true' the gate stands down
#    (kind: ci_gate_stood_down) and the merge proceeds without a CI signal —
#    a distinct outcome from both "green" and "overridden" (D#1944).
# 3. Merges the PR via squash, SHA-pinned to the one head read at the start:
#    labels, Gate 1 receipt, CI and the merge call are about that commit. A new
#    commit ends the run; a 409 is retried once, for that commit only. Deletes the
#    branch unless scripts/lib/pr-dependents.sh finds an open PR still
#    based on it (D#2020) — deleting a branch an open PR depends on closes
#    that PR, so the branch is kept instead and a warning is printed
#    naming the dependent(s) and how to retarget them.
# 4. On success, runs post-merge-hook.sh with the same PR/discussion args.
# 5. Tees hook output to .autonomous-team/dashboard-logs/manual-merge-<PR>.log.
# 6. Exits with the hook's exit code so callers can detect failure.
#
# 3b. Cloud decide gate (engine bridge): with cloud_bridge.operate true in
#    .autonomous-team/config.json, scripts/hooks/pre-merge.d/cloud-decide.sh asks the
#    cloud (decide engine_merge, request_key merge:<pr>:<head sha>) right before each
#    squash-merge attempt. act / announce proceed; ask exits 3, halted exits 4, and an
#    unreachable, slow or malformed answer exits 5 with no merge (fail closed). Every
#    refusal reports the merge lane as `refused`. With operate false or absent: no change.
#
# This ensures that manual merges by Team Lead always run the same post-merge
# bookkeeping (stats, team-log, wiki sync, etc.) as the loop auto-merge path.
#
# ⚠ BACKGROUND EXECUTION REQUIRED (D#1614 AC-11): the CI-status gate blocks up
# to CI_MAX_WAIT_SECONDS (default 1200s / 20 min) waiting on GitHub Actions.
# When Team Lead invokes this script directly via Agent()/Bash, it MUST pass
# run_in_background: true — a foreground call now stalls the whole session for
# up to 20 minutes (see memory feedback_run_agents_in_background). This was
# already true pre-D#1614 for the post-merge-hook tail; it is now the dominant
# cost of a call to this script.

set -euo pipefail

# A --check-only run writes nothing, Python cache folders included; set before
# the first library is read.
[[ " $* " != *" --check-only "* ]] || export PYTHONDONTWRITEBYTECODE=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# Test mode is MERGE_GATE_TEST_MODE=1, an ordinary environment variable. It only
# runs against a `gh` stand-in: FX_TEST_GH names it, it is the `gh` found on PATH
# (so every script and program called from here gets it too), and it says
# "fx-test-gh" in its first lines. Without that nothing is merged. This stops a
# left-over variable or a half set-up test; someone with a shell can always call
# gh directly.
if [[ "${MERGE_GATE_TEST_MODE:-}" == "1" ]]; then
  _fx_gh="$(command -v gh 2>/dev/null || true)"
  if [[ "$_fx_gh" != /* || -z "${FX_TEST_GH:-}" || ! "$_fx_gh" -ef "$FX_TEST_GH" ]] ||
     ! head -n 5 "$FX_TEST_GH" 2>/dev/null | grep -q 'fx-test-gh'; then
    echo "[merge-and-hook] ERROR: MERGE_GATE_TEST_MODE=1, but the gh that would run is not a named test stand-in (FX_TEST_GH). Refusing to merge. Unset MERGE_GATE_TEST_MODE for a real merge." >&2
    exit 1
  fi
  unset _fx_gh
else
  # Each of these can stand in for real evidence: the test results, the PR body,
  # labels' provenance, the CI result, the head, the dependents, the plane and
  # the merge call itself. Outside test mode none is read from the environment.
  # "${!PREFIX_@}" is the shell itself: compgen is missing from a bash built
  # without completion, and the list it printed came out empty there.
  for _fx_var in "${!GATE1_RECEIPT_@}" "${!TWO_GATE_PR_BODY_@}" "${!CI_STATUS_@}" \
      "${!CI_PR_FILES_@}" "${!CI_PROVENANCE_BLOCKED_@}" "${!CI_KILL_SWITCH_@}" \
      "${!PR_DEP_@}" "${!PR_DEPENDENTS_@}" "${!PR_PLANE_@}" \
      CI_MERGE_MODE CI_ENGINE_REPOS_EXTRA STEP5_TEST_MODE; do
    if ! unset -v "$_fx_var" || [[ -n "${!_fx_var+set}" ]]; then
      echo "[merge-and-hook] ERROR: $_fx_var is set in the environment and cannot be cleared. Refusing to merge." >&2
      exit 1
    fi
  done
  unset _fx_var
fi
# shellcheck disable=SC1091  # scripts/lib/project-root.sh
source "$SCRIPT_DIR/lib/project-root.sh" || exit 1
PROJECT_ROOT="$(fx_project_root)" || exit 1
# Export AUTONOMOUS_TEAM_STATE_DIR from the project's project.json so the audit
# row and the Gate 1 receipt lookup use the dir gate1-invoke.sh wrote to.
# shellcheck source=scripts/lib/state-dir.sh
source "$SCRIPT_DIR/lib/state-dir.sh" || exit 1
# Authorisation inputs (the cloud operate switch) come from the trusted main checkout,
# never from the cwd or a PR checkout.
TRUSTED_ROOT="$(fx_trusted_main_root)" || exit 1
# shellcheck source=scripts/lib/repo-resolve.sh
source "$SCRIPT_DIR/lib/repo-resolve.sh"
# shellcheck source=scripts/lib/pr-plane.sh
source "$SCRIPT_DIR/lib/pr-plane.sh"
# Every gh call in this script is PR-side — labels, head SHA, base ref, the
# merge itself, the dependents lookup, the CI check-runs — so they all take
# _PR_REPO, the plane resolved below from --pr/--plane (D#2563). The one
# Discussion-side read is the HG-7 resolution below, which needs both: the PR
# body lives on the PR's plane and the Discussion it names lives in the
# Discussion repo. _DISCUSSION_REPO is legitimately empty in a fork with no
# private twin; resolve_pr_discussion falls back to the PR's own plane slug
# in that case, which is what it did before there were two names for this.
_DISCUSSION_REPO="$(_resolve_discussion_repo)"

# shellcheck source=scripts/lib/two-gate-check.sh
source "$SCRIPT_DIR/lib/two-gate-check.sh"
# shellcheck source=scripts/lib/resolve-pr-discussion.sh
source "$SCRIPT_DIR/lib/resolve-pr-discussion.sh"
# shellcheck source=scripts/lib/ci-status-check.sh
source "$SCRIPT_DIR/lib/ci-status-check.sh"
# shellcheck source=scripts/lib/pr-dependents.sh
source "$SCRIPT_DIR/lib/pr-dependents.sh"
# shellcheck source=scripts/lib/merge-gate-labels.sh
source "$SCRIPT_DIR/lib/merge-gate-labels.sh"
# shellcheck source=scripts/lib/plane-merge-guards.sh
source "$SCRIPT_DIR/lib/plane-merge-guards.sh"
# shellcheck source=scripts/lib/merge-check-only.sh
source "$SCRIPT_DIR/lib/merge-check-only.sh"

# ── Argument parsing ──────────────────────────────────────────────────────────
PR=""
PLANE_ARG=""
DISC=""
FORCE_NO_TWO_GATE=false
FORCE_NO_CI=false
FORCE_NO_BROWSER_TEST=false
BYPASS_REASON=""
CHECK_ONLY=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pr)               PR="$2";            shift 2 ;;
    --plane)            PLANE_ARG="$2";     shift 2 ;;
    --discussion)       DISC="$2";          shift 2 ;;
    --force-no-two-gate) FORCE_NO_TWO_GATE=true; shift 1 ;;
    --force-no-ci)      FORCE_NO_CI=true;    shift 1 ;;
    --force-no-browser-test) FORCE_NO_BROWSER_TEST=true; shift 1 ;;
    --bypass-reason)    BYPASS_REASON="$2"; shift 2 ;;
    --check-only)       CHECK_ONLY=true;     shift 1 ;;
    *)
      echo "[merge-and-hook] unknown argument: $1" >&2
      echo "Usage: $0 --pr <PR_NUMBER> [--discussion <DISC_NUMBER>] [--force-no-two-gate [--bypass-reason <text>]] [--force-no-ci [--bypass-reason <text>]] [--force-no-browser-test --bypass-reason <text>] [--plane code|discussion] [--check-only]" >&2
      exit 1
      ;;
  esac
done

if [[ -z "$PR" ]]; then
  echo "[merge-and-hook] --pr is required" >&2
  exit 1
fi

# ── Plane resolution (D#2563) — before any side effect ───────────────────────
# A PR number alone is ambiguous across the two planes. Resolve once, here,
# before every gate below (label check, freshness check, browser-test,
# Two-Gate, mergeability, CI, the merge itself). Everything below uses
# _PR_REPO exclusively; nothing downstream re-probes.
if [[ "$CHECK_ONLY" == "true" ]]; then
  _FORCED=()
  [[ "$FORCE_NO_TWO_GATE" != "true" ]] || _FORCED+=(--force-no-two-gate)
  [[ "$FORCE_NO_CI" != "true" ]] || _FORCED+=(--force-no-ci)
  [[ "$FORCE_NO_BROWSER_TEST" != "true" ]] || _FORCED+=(--force-no-browser-test)
  mc_start ${_FORCED[@]+"${_FORCED[@]}"}
fi

pm_merge_config_ok "$TRUSTED_ROOT" || exit 1
pm_pin_host "$TRUSTED_ROOT" || exit 1
PLANE_ARG="$(pm_default_plane "$TRUSTED_ROOT" "$PLANE_ARG")" || exit 1
if ! pr_plane_resolve "$PR" "$PLANE_ARG"; then
  exit 1
fi
_PR_REPO="${PR_PLANE_REPO:?plane unresolved}"

# ── One head for the whole run ────────────────────────────────────────────────
# Read once, here, before anything about the pull request is looked at: every
# later check, the changed-file list included, is then about this commit or the
# run ends. GitHub refuses the merge too if the branch has moved
# (--match-head-commit).
_HEAD="$(_ci_fetch_head_sha "$PR" "$_PR_REPO" || true)"
if [[ -z "$_HEAD" ]]; then
  echo "[merge-and-hook] ERROR: could not resolve current head SHA for PR #$PR." >&2
  exit 1
fi
CI_STATUS_PIN="$_HEAD"
[[ "$CHECK_ONLY" != "true" ]] || mc_head "$_HEAD" "$PR" "$_PR_REPO"

_PM_GATE=author_trusted
[[ "$PR_PLANE_NAME" != "discussion" ]] || _PM_GATE=overlay_only
mc_gate "$_PM_GATE"
pm_merge_guards "$TRUSTED_ROOT" "$PR" "$_PR_REPO" "$PR_PLANE_NAME" || exit 1
# Without mirroring the guard does nothing, so it has not run.
if pc_mirror_wanted "$TRUSTED_ROOT"; then mc_pass; fi
mc_gate ""

# --force-no-ci suppresses the only machine signal that anything was verified.
# An unexplained one leaves an audit row that records the act and nothing about
# why, which is what made the existing rows uninterpretable. Validated here,
# before ANY side effect, so a rejected invocation leaves no audit row at all.
if [[ "$FORCE_NO_CI" == "true" && -z "${BYPASS_REASON//[[:space:]]/}" ]]; then
  echo "[merge-and-hook] ERROR: --force-no-ci requires --bypass-reason <text> (non-empty). Refusing to merge PR #$PR." >&2
  echo "[merge-and-hook] Say what you are overriding and why — the audit row is the only record this merge was not CI-verified." >&2
  exit 1
fi

# Same contract for --force-no-browser-test, and validated in the same place
# and for the same reason: before ANY side effect, so a rejected invocation
# leaves no audit row at all. An unexplained bypass records that a dashboard PR
# merged untested and nothing about why, which is the silent skip this gate
# exists to end.
if [[ "$FORCE_NO_BROWSER_TEST" == "true" && -z "${BYPASS_REASON//[[:space:]]/}" ]]; then
  echo "[merge-and-hook] ERROR: --force-no-browser-test requires --bypass-reason <text> (non-empty). Refusing to merge PR #$PR." >&2
  echo "[merge-and-hook] Say what you are overriding and why — the audit row is the only record this dashboard PR was never browser-tested." >&2
  exit 1
fi

# ── The project's own merge steps (docs/project-hooks.md) ────────────────────
# Read from the trusted main checkout, before any side effect.
# shellcheck source=scripts/lib/project-hooks.sh
source "$SCRIPT_DIR/lib/project-hooks.sh" || exit 1
mc_gate merge_gate
_MERGE_GATE="$(ph_script "$TRUSTED_ROOT" merge_gate)" || { MC_ALL="$MC_ALL merge_gate"; exit 1; }
mc_gate ""
_HANDOFF="$(ph_script "$TRUSTED_ROOT" merge_handoff)" || exit 1
ph_unknown_keys "$TRUSTED_ROOT"
# Also with neither set: a local change to the config can have taken one out.
ph_unlike_main "$TRUSTED_ROOT" ${_MERGE_GATE:+"$_MERGE_GATE"} ${_HANDOFF:+"$_HANDOFF"}
# A handoff is for the code plane; the other plane is merged here as always.
[[ "$PR_PLANE_NAME" == "code" ]] || _HANDOFF=""
if [[ -n "$_HANDOFF" && ( "$FORCE_NO_CI" == "true" || "$FORCE_NO_TWO_GATE" == "true" || "$FORCE_NO_BROWSER_TEST" == "true" ) ]]; then
  echo "[merge-and-hook] ERROR: project_hooks.merge_handoff is set: no --force flag is honoured when a merge is handed off. Refusing PR #$PR." >&2
  exit 1
fi
[[ -z "$_MERGE_GATE" ]] || MC_ALL="${MC_ALL/ same_head/ merge_gate same_head}"
# A run that ends in the handoff leaves the queue's own contexts to the queue
# (ci-status-check.sh). A check does not: its "ok" may be merged on by hand.
[[ -z "$_HANDOFF" || "$CHECK_ONLY" == "true" ]] || { CI_STATUS_QUEUE_HANDOFF=1; mc_head "$_HEAD" "$PR" "$_PR_REPO"; }
# How this run was asked, for both scripts: flag names only, never the reason.
_FORCE_USED=""
[[ "$FORCE_NO_CI" != "true" ]] || _FORCE_USED+=" --force-no-ci"
[[ "$FORCE_NO_TWO_GATE" != "true" ]] || _FORCE_USED+=" --force-no-two-gate"
[[ "$FORCE_NO_BROWSER_TEST" != "true" ]] || _FORCE_USED+=" --force-no-browser-test"
export FX_MERGE_CHECK_ONLY="$CHECK_ONLY" FX_MERGE_FORCE="${_FORCE_USED# }" FX_MERGE_BYPASS_REASON_GIVEN=false
[[ -z "${BYPASS_REASON//[[:space:]]/}" ]] || FX_MERGE_BYPASS_REASON_GIVEN=true
# FX_MERGE_EXCEPTION="<pr>:<text>" hands <text> to the project's scripts, for
# that pull request only; it is never silent.
if [[ -n "${FX_MERGE_EXCEPTION:-}" && -n "$_MERGE_GATE$_HANDOFF" ]]; then
  if [[ "$FX_MERGE_EXCEPTION" != "$PR:"?* ]]; then
    echo "[merge-and-hook] ERROR: FX_MERGE_EXCEPTION must be \"$PR:<text>\" for this pull request. Refusing PR #$PR." >&2
    exit 1
  fi
  export FX_MERGE_EXCEPTION="${FX_MERGE_EXCEPTION#"$PR":}"
  echo "[merge-and-hook] an exception was given to the project's merge scripts (FX_MERGE_EXCEPTION): ${FX_MERGE_EXCEPTION//[^[:print:]]/?}" >&2
  ci_write_audit "merge_exception" "$PR" "$_HEAD" "" "" "$FX_MERGE_EXCEPTION"
fi

# Ends the run unless the PR's head is still the one the run began with.
_require_same_head() {
  local now
  now="$(_ci_fetch_head_sha "$PR" "$_PR_REPO" || true)"
  [[ "$now" == "$_HEAD" ]] && return 0
  if [[ -z "$now" ]]; then
    echo "[merge-and-hook] ERROR: could not resolve current head SHA for PR #$PR." >&2
  else
    echo "[merge-and-hook] ERROR: the pull request got a new commit during the check, start again (PR #$PR: checked $_HEAD, now $now). No merge call was made for the new commit." >&2
  fi
  exit 1
}

# ── Product-PR refusal (D#6 S2-OWN) ───────────────────────────────────────────
# The product pipeline pushes its work to branches named fx/<run>-g<gen> and
# leaves the merge to a person. This wrapper is the internal loop's merge path,
# so it must never be the thing that merges one, even by mistake. Refused on the
# discussion plane (the private repo the pipeline builds on). A repo with a
# single plane resolves to "code" while being the same repo as the Discussion
# plane, so the repo slug is compared as well; otherwise a single-repo setup
# would skip the refusal.
#
# Runs before the label, freshness, CI and merge steps below: it costs one API
# call and leaves nothing behind. No --force flag, for the same reason the
# label gate has none: the merge is simply not this script's to make. An
# unreadable head branch refuses as well, since "could not tell" must not read
# as "not a product PR".
if [[ "${PR_PLANE_NAME:-}" == "discussion" || ( -n "$_DISCUSSION_REPO" && "$_PR_REPO" == "$_DISCUSSION_REPO" ) ]]; then
  mc_gate product_branch
  _HEAD_REF_RC=0
  _HEAD_REF="$(gh pr view "$PR" --repo "$_PR_REPO" --json headRefName --jq .headRefName 2>/dev/null)" || _HEAD_REF_RC=$?
  if [[ "$_HEAD_REF_RC" -ne 0 || -z "$_HEAD_REF" ]]; then
    echo "[merge-and-hook] ERROR: could not read PR #$PR's head branch, so cannot tell whether it is a product PR. Refusing to merge." >&2
    exit 1
  fi
  if [[ "$_HEAD_REF" == fx/* ]]; then
    echo "[merge-and-hook] ERROR: product PR: the owner merges it by hand. PR #$PR's head branch '$_HEAD_REF' starts with fx/. Refusing to merge; no merge call was made." >&2
    echo "[merge-and-hook] fx/ is reserved for the cloud's install: its install and update pull requests are merged by the owner, never by this script. If this is the engine's own work, its branch was named wrongly; use another prefix (for example engine/<name> or <name>) and open the PR again from that branch. scripts/lib/branch-name-guard.sh check <branch> says whether a name is allowed." >&2
    exit 1
  fi
  mc_pass
fi

LOG_DIR="${MERGE_AND_HOOK_LOG_DIR:-$PROJECT_ROOT/.autonomous-team/dashboard-logs}"
[[ "$CHECK_ONLY" == "true" ]] || mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/manual-merge-${PR}.log"

# ── Step 0-: merge-gate label check (D#2455) ─────────────────────────────────
# The loop auto-merge path refuses a PR carrying any of the eight NACK labels,
# and refuses one missing an unconditionally-required pass label. This path
# refused neither: nine labels, zero reads, so a PR could be correctly marked
# unmergeable, correctly refused by the loop, and then merged by hand. Two of
# the eight exist for no purpose other than stopping a merge, and they stopped
# nothing here.
#
# No label name is spelled out anywhere in this file, comments included. That
# is checkable rather than stylistic: grep this file for any of the nine and
# the only thing that comes back is the source line below. The label set comes
# from
# scripts/lib/merge-gate-labels.sh, which is the same array the loop iterates —
# two lists that have to agree is what produced this gap, and a ninth label
# added there gates both paths without touching either script.
#
# This runs before every other gate, ahead of the browser-test gate that used
# to hold that spot: it is one API call, needs no diff, and a PR someone has
# explicitly marked as held should not cost a Two-Gate audit row or a
# 20-minute CI wait before being refused. One fetch serves all nine labels —
# no per-label round trip.
#
# There is deliberately NO --force flag here, unlike the CI, Two-Gate and
# browser-test gates below. Those three override a signal an operator may be
# unable to obtain: CI can be switched off, a browser-tester may not be
# spawnable. A label gate has no such failure mode — the remedy is to remove
# the label or get the review, both always available to whoever is running the
# merge, and both leave a visible trail on the PR itself rather than an audit
# row nobody reads. An override would be a strictly worse record of the same
# decision. The mergeability probe below already has no --force for the same
# shape of reason. This makes the two hold-only labels un-overridable on this
# path, which is the correct answer for two labels that mean nothing else.
mc_gate labels
_GATE_LABELS="$(gh pr view "$PR" --repo "$_PR_REPO" --json labels --jq '.labels[].name' 2>/dev/null || echo "")"

_NACK_FOUND=""
for _gate_label in "${MERGE_GATE_NACK_LABELS[@]}"; do
  if grep -qx -- "$_gate_label" <<<"$_GATE_LABELS"; then
    _NACK_FOUND="$_gate_label"
    break
  fi
done
if [[ -n "$_NACK_FOUND" ]]; then
  echo "[merge-and-hook] ERROR: PR #$PR carries the '$_NACK_FOUND' label, which blocks a merge. Refusing to merge." >&2
  echo "[merge-and-hook] The loop auto-merge path refuses this same PR at its merging phase; this path now does too." >&2
  echo "[merge-and-hook] There is no override flag: remove '$_NACK_FOUND' from the PR once the reason for it is resolved, and run this again." >&2
  exit 1
fi

_REQUIRED_MISSING=""
for _gate_label in "${MERGE_GATE_REQUIRED_PASS_LABELS[@]}"; do
  if ! grep -qx -- "$_gate_label" <<<"$_GATE_LABELS"; then
    _REQUIRED_MISSING="$_gate_label"
    break
  fi
done
if [[ -n "$_REQUIRED_MISSING" ]]; then
  echo "[merge-and-hook] ERROR: PR #$PR does not carry the required '$_REQUIRED_MISSING' label. Refusing to merge." >&2
  echo "[merge-and-hook] The loop auto-merge path requires it unconditionally, and CLAUDE.md's Merge Gate Protocol has always described it as required here too." >&2
  echo "[merge-and-hook] Spawn a code-reviewer and let it label the PR. There is no override flag." >&2
  exit 1
fi
echo "[merge-and-hook] merge-gate labels OK for PR #$PR — no blocking label present, every required label present."
mc_pass
mc_gate label_freshness

# ── Step 0-b: pass-label freshness check (D#2462) ─────────────────────────────
# A review label is applied to the PR, not pinned to a commit. If the head
# moves after the label lands — a force-push, a further commit, a retarget —
# the label still reads as satisfied even though the code it attests to is
# gone. The loop path already guards against this at its merging phase
# (loop-phased-step5.sh's _invalidate_stale_pass_labels, reading the same
# issue-timeline events used below); this path did not, so a force-pushed fix
# round after a passing review still merged on a review of the PREVIOUS head.
# Measured directly for D#2462: labeling a PR, pushing a further commit, then
# running this script merged without refusal.
#
# Reuses the loop's signal — the issue timeline's labeled /
# head_ref_force_pushed / committed / base_ref_* events — but this path fails
# CLOSED where the loop deliberately fails open (see that function's own
# comments). A single manual merge that cannot confirm what it is approving
# should refuse rather than assume the label still holds; the loop re-checks
# every few minutes and can afford to wait for better data next pass, this
# script cannot. That divergence is intentional, not something to reconcile —
# the loop's fail-open behaviour is unchanged and out of scope here.
#
# No --force flag, for the same reason the label-presence checks above have
# none: the remedy — a review of the current head, whose reviewer sets the label
# with scripts/refresh-gate-label.sh and the sha it reviewed (D#2535; a bare
# `gh pr edit --add-label` on an already-present label is a no-op and writes no
# new event) — is always available and leaves a visible trail on the PR itself.
_TIMELINE_RC=0
_TIMELINE="$(gh api "repos/${_PR_REPO}/issues/${PR}/timeline" --paginate \
  -q '.[] | select(.event=="labeled" or .event=="head_ref_force_pushed" or .event=="committed" or (.event // "" | startswith("base_ref_"))) | "\(.created_at // .committer.date)\t\(.event)\t\(.label.name // "")\t\(.id // "" | tostring)"' \
  2>/dev/null)" || _TIMELINE_RC=$?
if [[ "$_TIMELINE_RC" -ne 0 ]]; then
  echo "[merge-and-hook] ERROR: could not fetch PR #$PR's issue timeline to verify pass-label freshness against the current head. Refusing to merge rather than trusting a label that may predate a later push." >&2
  exit 1
fi
# Every label on a PR leaves a 'labeled' event, so an empty answer is not one.
if [[ -z "$_TIMELINE" ]]; then
  echo "[merge-and-hook] ERROR: PR #$PR's issue timeline came back empty, so pass-label freshness cannot be verified. Refusing to merge." >&2
  exit 1
fi

# Event id, not clock: the stamps can be skewed, so a force-push may be dated
# before a label that was set after it. GitHub assigns the id when it creates
# the event. A pass label counts only if the id of its last 'labeled' event is
# greater than that of every force-push and base_ref_* event. 'committed'
# events carry no id and keep the date rule. Any other line without a numeric
# id is unreadable. Ids are compared as digit strings (length, then text),
# never as awk floats.
if ! printf '%s\n' "$_TIMELINE" | awk -F'\t' '$2!="committed" && $4 !~ /^[0-9]+$/ {bad=1} END{exit bad}'; then
  echo "[merge-and-hook] ERROR: PR #$PR's issue timeline has a labeled, force-push or base_ref event without a numeric id, so pass-label freshness cannot be verified. Refusing to merge." >&2
  exit 1
fi

_STALE_AFTER_EVENT="$(printf '%s\n' "$_TIMELINE" | awk -F'\t' '
  $2=="head_ref_force_pushed" || $2=="committed" || $2 ~ /^base_ref_/ {ev=$2}
  END{print ev}')"

if [[ -n "$_STALE_AFTER_EVENT" ]]; then
  for _gate_label in "${MERGE_GATE_REQUIRED_PASS_LABELS[@]}"; do
    _VERDICT="$(printf '%s\n' "$_TIMELINE" | awk -F'\t' -v want="$_gate_label" '
      function gt(a, b) { a = a ""; b = b ""; return length(a) != length(b) ? length(a) > length(b) : a > b }
      function norm(x) { sub(/^0+/, "", x); return x == "" ? "0" : x }
      $2=="committed" { if ($1 > maxc) maxc = $1; next }
      $2=="labeled" { if ($3==want && (!lseen || gt(norm($4), lid))) { lseen=1; lid=norm($4); lts=$1 }; next }
      $2=="head_ref_force_pushed" || $2 ~ /^base_ref_/ { if (!mseen || gt(norm($4), mid)) { mseen=1; mid=norm($4); mev=$2; mts=$1 } }
      END{ if (!lseen) print "NOLABEL"
           else if (mseen && !gt(lid, mid)) print "STALE\t" lts "\t" mev "\t" mts
           else if (maxc > lts) print "STALE\t" lts "\tcommitted\t" maxc
           else print "OK" }')"
    if [[ "$_VERDICT" == "NOLABEL" ]]; then
      echo "[merge-and-hook] ERROR: PR #$PR carries '$_gate_label' but the issue timeline has no 'labeled' event for it, so its freshness against the current head ($_STALE_AFTER_EVENT) cannot be verified. Refusing to merge." >&2
      exit 1
    fi
    if [[ "$_VERDICT" != "OK" ]]; then
      IFS=$'\t' read -r _ _LABEL_TS _MOVE_EV _MOVE_TS <<<"$_VERDICT"
      echo "[merge-and-hook] ERROR: PR #$PR's '$_gate_label' label is stale — labeled $_LABEL_TS, but $_MOVE_EV happened after, at $_MOVE_TS. The reviewed commit is not the current head. Refusing to merge." >&2
      echo "[merge-and-hook] Have the new head reviewed; the reviewer then sets the label with the sha it reviewed: bash scripts/refresh-gate-label.sh $PR $_gate_label <reviewed sha> $_PR_REPO. There is no override flag for this check." >&2
      exit 1
    fi
  done
  echo "[merge-and-hook] pass-label freshness OK for PR #$PR — every required pass label was set after the last force-push or retarget, and no commit is dated after it."
fi
mc_pass
mc_gate browser_test

# ── Step 0a: browser-test gate (D#2332) ───────────────────────────────────────
# This runs before every other gate on purpose. It is two API calls at most, it
# is the cheapest refusal in the script, and running it first means a blocked
# dashboard merge never gets as far as the Two-Gate bypass audit row or the
# 20-minute CI wait.
#
# The "does this PR touch the dashboard" decision is delegated to
# check-pr-dashboard-touched.sh — the same script loop-phased-step5.sh's
# _dashboard_touched wrapper calls. Deliberately not reimplemented here: two
# implementations of one predicate is how the two paths would drift back apart,
# which is the defect this is fixing.
#
# It exits 2 when the diff cannot be read. That refuses, unless the operator
# steps over this gate with --force-no-browser-test.
_BROWSER_GATE_SCRIPT="$SCRIPT_DIR/check-pr-dashboard-touched.sh"
if [[ ! -f "$_BROWSER_GATE_SCRIPT" ]]; then
  echo "[merge-and-hook] ERROR: $_BROWSER_GATE_SCRIPT is missing — cannot tell whether PR #$PR touches the dashboard. Refusing to merge rather than assuming it does not." >&2
  exit 1
fi
_BROWSER_RC=0
bash "$_BROWSER_GATE_SCRIPT" "$PR" "$_PR_REPO" || _BROWSER_RC=$?
if [[ "$_BROWSER_RC" -ne 1 && "$_BROWSER_RC" -ne 0 && "$FORCE_NO_BROWSER_TEST" != "true" ]]; then
  echo "[merge-and-hook] ERROR: cannot tell whether PR #$PR touches dashboard/ (exit $_BROWSER_RC). Refusing to merge; run this again." >&2
  exit 1
fi
if [[ "$_BROWSER_RC" -ne 1 ]]; then
  _BROWSER_LABELS="$(gh pr view "$PR" --repo "$_PR_REPO" --json labels --jq '.labels[].name' 2>/dev/null || echo "")"
  if [[ "$_BROWSER_RC" -eq 0 ]] && grep -qx "browser-test-passed" <<<"$_BROWSER_LABELS"; then
    mc_pass
    echo "[merge-and-hook] PR #$PR touches dashboard/ and carries browser-test-passed — browser-test gate satisfied."
  elif [[ "$FORCE_NO_BROWSER_TEST" == "true" ]]; then
    echo "[merge-and-hook] WARNING: --force-no-browser-test used for PR #$PR — merging a dashboard PR that was never browser-tested!" >&2
    echo "[merge-and-hook] WARNING: This bypass is logged to the audit trail. Use sparingly." >&2
    echo "[merge-and-hook] Bypass reason: $BYPASS_REASON" >&2
    # Reuses ci_write_audit rather than hand-rolling a second JSON writer: it
    # escapes the reason text properly and resolves the same audit path every
    # other row in this script lands in. The kind is what carries the meaning.
    ci_write_audit "manual_merge_browser_test_bypass" "$PR" "" "" "" "$BYPASS_REASON"
    mc_override browser_test
    echo "[merge-and-hook] Audit row written: kind=manual_merge_browser_test_bypass pr=$PR" >&2
  else
    echo "[merge-and-hook] ERROR: PR #$PR touches dashboard/ but does not carry the browser-test-passed label. Refusing to merge." >&2
    echo "[merge-and-hook] The loop auto-merge path blocks this same PR at its merging phase; this path now does too." >&2
    echo "[merge-and-hook] Spawn a browser-tester and let it label the PR, or override with --force-no-browser-test --bypass-reason \"<why>\" (logged to the audit trail)." >&2
    exit 1
  fi
fi

# ── Step 0: Two-Gate marker check ─────────────────────────────────────────────
mc_gate two_gate
if [[ "$FORCE_NO_TWO_GATE" == "true" && "$CHECK_ONLY" == "true" ]]; then
  # Asked only for the notice about what runs after the merge.
  gate1_receipt_check "$PR" "$_PR_REPO" "$_HEAD" >/dev/null 2>&1 || true
  [[ -z "${GATE1_RECEIPT_CHECK_NOTICE:-}" ]] || echo "[merge-and-hook] $GATE1_RECEIPT_CHECK_NOTICE" >&2
  mc_override two_gate
elif [[ "$FORCE_NO_TWO_GATE" == "true" ]]; then
  # Escape hatch — log loudly and write audit row, then continue.
  echo "[merge-and-hook] WARNING: --force-no-two-gate used for PR #$PR — bypassing Two-Gate check!" >&2
  echo "[merge-and-hook] WARNING: This bypass is logged to the audit trail. Use sparingly." >&2
  if [[ -n "$BYPASS_REASON" ]]; then
    echo "[merge-and-hook] Bypass reason: $BYPASS_REASON" >&2
  fi

  # D#2566 PR-2: record what was actually bypassed, not just that a bypass
  # happened. This does not gate anything here — FORCE_NO_TWO_GATE already
  # decided to proceed — it only makes the audit row honest about whether a
  # receipt existed. gate1_receipt_check is available here because this
  # script sources two-gate-check.sh above, which sources it in turn.
  gate1_receipt_check "$PR" "$_PR_REPO" "$_HEAD" >/dev/null 2>&1 || true
  [[ -z "${GATE1_RECEIPT_CHECK_NOTICE:-}" ]] || echo "[merge-and-hook] $GATE1_RECEIPT_CHECK_NOTICE" >&2
  _GATE1_RECEIPT_STATE="${GATE1_RECEIPT_CHECK_STATE:-unknown}"
  if [[ "$_GATE1_RECEIPT_STATE" == "tests_failed" ]]; then
    echo "[merge-and-hook] WARNING: you are merging over a failed Gate 1: $GATE1_RECEIPT_CHECK_REASON" >&2
  fi
  if [[ "$_GATE1_RECEIPT_STATE" == "absent" ]]; then
    _GATE1_RECEIPT_ABSENT=true
  else
    _GATE1_RECEIPT_ABSENT=false
  fi

  # Write audit row to <state_dir>/audit.jsonl
  _AUDIT_DIR="${AUTONOMOUS_TEAM_STATE_DIR:-$HOME/.autonomous-forever-state}"
  _AUDIT_FILE="$_AUDIT_DIR/audit.jsonl"
  _AUDIT_USER="${USER:-unknown}"
  _AUDIT_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date +%Y-%m-%dT%H:%M:%SZ)"
  _AUDIT_REASON="${BYPASS_REASON:-}"
  mkdir -p "$_AUDIT_DIR"
  printf '%s\n' "{\"kind\":\"manual_merge_two_gate_bypass\",\"pr\":$PR,\"user\":\"$_AUDIT_USER\",\"timestamp\":\"$_AUDIT_TS\",\"reason\":\"$_AUDIT_REASON\",\"gate1_receipt_absent\":$_GATE1_RECEIPT_ABSENT,\"gate1_receipt_state\":\"$_GATE1_RECEIPT_STATE\"}" >> "$_AUDIT_FILE"
  echo "[merge-and-hook] Audit row written: kind=manual_merge_two_gate_bypass pr=$PR gate1_receipt_state=$_GATE1_RECEIPT_STATE" >&2
else
  if ! check_two_gate_markers "$PR" "$_PR_REPO" "$_HEAD"; then
    echo "[merge-and-hook] Two-Gate check FAILED for PR #$PR: $TWO_GATE_FAIL_REASON" >&2
    # Failing tests are fixed, not stepped over: no bypass is suggested then.
    gate1_receipt_check "$PR" "$_PR_REPO" "$_HEAD" >/dev/null 2>&1 || true
    if [[ "${GATE1_RECEIPT_CHECK_STATE:-}" == "tests_failed" ]]; then
      echo "[merge-and-hook] Fix the failing tests, push, and run gate1-invoke.sh again." >&2
    elif [[ "$TWO_GATE_FAIL_REASON" == *"has no test command"* || "$TWO_GATE_FAIL_REASON" == *"declares no tests"* ]]; then
      # A missing test command is added, not stepped over either.
      echo "[merge-and-hook] Add the test command as said above, run gate1-invoke.sh --pr $PR, then this merge step again." >&2
    elif [[ "$TWO_GATE_FAIL_REASON" == *"Run: bash "*"gate1-invoke.sh --pr"* ]]; then
      echo "[merge-and-hook] Run the line(s) above, then this merge step again." >&2
    else
      echo "[merge-and-hook] Add Gate 1 and Gate 2 markers to the PR body, or use --force-no-two-gate to bypass." >&2
    fi
    exit 1
  fi
  echo "[merge-and-hook] Two-Gate check passed for PR #$PR."
  if [[ -n "${GATE1_RECEIPT_CHECK_VOUCHER:-}" ]]; then
    echo "[merge-and-hook] Gate 1 was not run by the engine: $GATE1_RECEIPT_CHECK_VOUCHER."
    ci_write_audit "gate1_external_checker" "$PR" "$_HEAD" "" "" "$GATE1_RECEIPT_CHECK_VOUCHER"
  fi
  mc_pass
fi
mc_gate security_review

# ── Step 0b: HG-7 (D#1588 Batch B) — external-provenance forces security review ──
# A PR whose originating Discussion is provenance:external is NOT eligible for
# the Team-Lead direct-merge exception (CLAUDE.md "Merge Gate Protocol") —
# security-review-passed is a hard requirement here too, regardless of PR size
# or whether the diff itself looks trivial. --force-no-two-gate does not bypass
# this check; it only bypasses the Two-Gate marker check above.
#
# Security review finding (D#1588 Batch B round 2): this check used to be skippable
# just by omitting --discussion — an optional flag on this script. Now, when
# --discussion isn't passed, we derive the Discussion number from the PR body's
# own Closes/Fixes/Resolves D#N reference (same resolver post-merge-hook.sh
# uses). If the Discussion genuinely cannot be resolved, we FAIL CLOSED and
# refuse the direct-merge outright — "no discussion found" is never treated as
# "check not applicable", because that just moves the bypass one layer down.
_RESOLVED_DISC="$DISC"
if [[ -z "$_RESOLVED_DISC" ]]; then
  _RESOLVED_DISC="$(resolve_pr_discussion "$PR" "$_PR_REPO" "$_DISCUSSION_REPO" || true)"
  if [[ -n "$_RESOLVED_DISC" ]]; then
    echo "[merge-and-hook] Auto-detected Discussion #$_RESOLVED_DISC from PR #$PR body for the HG-7 check." >&2
  fi
fi

if [[ -z "$_RESOLVED_DISC" ]]; then
  echo "[merge-and-hook] ERROR: could not resolve a Discussion number for PR #$PR (no --discussion flag given, and no resolvable 'Closes/Fixes/Resolves D#N' reference in the PR body). Refusing the direct-merge shortcut — HG-7 (external-provenance forces security review) cannot be verified without a Discussion. Pass --discussion explicitly, or add a resolvable closing reference to the PR body." >&2
  exit 1
fi

_SEC_REQUIRED_RC=0
python3 "$REPO_ROOT/scripts/lib/external_intake_gate.py" security-required "$_RESOLVED_DISC" >/dev/null 2>&1 || _SEC_REQUIRED_RC=$?
# Exit-code contract (external_intake_gate.py security-required):
#   0 = required (provenance:external label confirmed present)
#   1 = confirmed NOT required (fetch succeeded, label confirmed absent)
#   3 = unknown/fetch failed — fail closed, treat as required (HG-1 invariant)
#   4 = required AND the originating Discussion's intake approval has been
#       dismissed by a post-approval edit since (R6, D#1672 merge-gate
#       re-check) — hard-blocked below regardless of PR size or the
#       Team-Lead direct-merge exception. An un-updated caller that only
#       checks `rc == 1` for "not required" falls into the existing
#       `else -> required` branch for rc=4 too, so this is backward-safe.
#   anything else = fail closed, treat as required
if [[ "$_SEC_REQUIRED_RC" -eq 4 ]]; then
  echo "[merge-and-hook] ERROR: Discussion #$_RESOLVED_DISC's intake approval was dismissed by a post-approval edit — the content a human approved is not necessarily the content this PR was built from. Refusing to merge. A maintainer must review the current Discussion body and re-apply intake-approved before this PR can merge." >&2
  exit 1
fi
if [[ "$_SEC_REQUIRED_RC" -eq 1 ]]; then
  _EXTERNAL_FORCES_SEC="false"
else
  _EXTERNAL_FORCES_SEC="true"
fi

if [[ "$_EXTERNAL_FORCES_SEC" == "true" ]]; then
  if [[ "$_SEC_REQUIRED_RC" -eq 0 ]]; then
    echo "[merge-and-hook] Discussion #$_RESOLVED_DISC is provenance:external — security-review-passed is a hard requirement (HG-7); the direct-merge exception does not apply." >&2
  else
    echo "[merge-and-hook] Could not confirm Discussion #$_RESOLVED_DISC's provenance label (rc=$_SEC_REQUIRED_RC, GitHub API fetch failed/unknown) — failing closed and treating security-review-passed as required (HG-1)." >&2
  fi
  _PR_LABELS="$(gh pr view "$PR" --repo "$_PR_REPO" --json labels --jq '.labels[].name' 2>/dev/null || echo "")"
  if ! grep -qx "security-review-passed" <<<"$_PR_LABELS"; then
    echo "[merge-and-hook] ERROR: PR #$PR traces back to Discussion #$_RESOLVED_DISC but lacks the security-review-passed label. Refusing to merge." >&2
    exit 1
  fi
  echo "[merge-and-hook] security-review-passed present — HG-7 requirement satisfied."
  mc_pass
else
  mc_not_needed
fi
mc_gate mergeable

# ── Step 0c: mergeability probe (D#2339) ──────────────────────────────────────
# A CONFLICTING PR gets zero check-runs from GitHub, so the CI wait below can
# never succeed on one: it burns the full CI_MAX_WAIT_SECONDS and then reports
# "CI wait timed out ... no github-actions check-runs registered yet for this
# head", which blames slow CI for a branch that simply conflicts. That cost
# twenty minutes on a real merge and a reviewer found the actual cause by hand.
# Asking GitHub the question directly costs one API call and answers it in
# under a second, so it goes before the wait rather than after it.
#
# No --force flag for this one, deliberately, unlike the CI, Two-Gate and
# browser-test gates beside it: there is nothing here for an operator to weigh.
# GitHub refuses the merge of a conflicting branch regardless of what this
# script decides, so an override would buy back the 1200-second timeout and
# nothing else. The remedy is to rebase, which is not a bypass.
if ! ci_probe_mergeable "$PR" "$_PR_REPO"; then
  # Name the field that ACTUALLY fired, not a guess at it. Either
  # mergeable=CONFLICTING or mergeStateStatus=DIRTY can refuse here, and the
  # DIRTY path is reached exactly when `mergeable` was UNKNOWN — so a message
  # hardcoding CONFLICTING would report a value GitHub never returned, which
  # is the same defect as calling a conflict "slow CI". Both raw observations
  # follow the trigger so the operator can see what was read.
  echo "[merge-and-hook] ERROR: PR #$PR cannot be merged — GitHub reports it as conflicting via ${CI_MERGE_PROBE_TRIGGER:-unknown trigger} (observed mergeable=${CI_MERGE_MERGEABLE:-unknown}, mergeStateStatus=${CI_MERGE_STATE_STATUS:-unknown}). Refusing to merge, without waiting on CI." >&2
  echo "[merge-and-hook] A conflicting branch never registers a check-run, so the CI wait below would have timed out after ${CI_MAX_WAIT_SECONDS}s and blamed slow CI." >&2
  _CONFLICT_HEAD="$(gh pr view "$PR" --repo "$_PR_REPO" --json headRefOid --jq .headRefOid 2>/dev/null || true)"
  ci_report_conflict "$PR" "$_PR_REPO" "${_CONFLICT_HEAD:-}"
  exit 1
fi
if [[ "$CI_MERGE_PROBE" == "unknown" ]]; then
  # Not a refusal. GitHub computes mergeability asynchronously, so "not
  # computed yet" is the expected answer for a branch pushed moments ago, and
  # the CI-status gate below re-checks on timeout anyway.
  echo "[merge-and-hook] mergeability probe inconclusive for PR #$PR (${CI_MERGE_PROBE_REASON:-no reason given}) — proceeding; the CI-status gate re-checks mergeability before reporting a timeout." >&2
else
  mc_pass
fi

# ── Step 0d: CI-status gate (D#1614) ──────────────────────────────────────────
# Real GitHub Actions CI must gate the merge, not run decoratively after it —
# GitHub-native required-status-checks is unavailable on this repo tier (403).
_CI_GREEN_SHA=""
# D#2271 PR-a: true once a decline-reason row (ci_gate_stood_down /
# manual_merge_ci_bypass) has actually been written for this run, so the
# ci_note_merge_if_unverified call at the bottom of this script knows not to
# add a second, redundant fallback row on top of one that already exists.
_CI_AUDIT_WRITTEN=false

# Provenance ordering (AC-15): an external-provenance PR touching
# .github/workflows/** cannot self-certify its own CI result until the
# D#1588 intake-approved human gate has cleared. This gate runs on every
# merge, --force-no-ci included; the flag overrides only the CI status
# result checked further down, never this gate.
mc_gate ci_provenance
if ! check_ci_provenance_gate "$PR" "$_PR_REPO" "$_RESOLVED_DISC"; then
  echo "[merge-and-hook] ERROR: CI-status gate refused for PR #$PR: $CI_STATUS_FAIL_REASON" >&2
  ci_write_audit "ci_gate_block" "$PR" "" "" "" "$CI_STATUS_FAIL_REASON"
  exit 1
fi

# The gate runs even when --force-no-ci is set, and the override is applied to
# its RESULT rather than skipping it. That ordering is the whole point: before
# this, the bypass short-circuited first, so the audit row it wrote had nothing
# to record — head_sha, failing_checks and run_url went in as empty strings in
# every stored row, and you could not tell "checks absent because CI is off"
# from "something was genuinely red". No --wait under the bypass: there is no
# reason to sit on a 20-minute poll for a result we are about to override.
if [[ "$FORCE_NO_CI" != "true" ]]; then
  echo "[merge-and-hook] waiting on CI status for PR #$PR (bounded, up to ${CI_MAX_WAIT_SECONDS}s)..."
fi
mc_pass ci_provenance
mc_gate ci
_CI_RC=0
if [[ "$FORCE_NO_CI" == "true" ]]; then
  check_ci_status "$PR" "$_PR_REPO" || _CI_RC=$?
else
  check_ci_status "$PR" "$_PR_REPO" --wait || _CI_RC=$?
fi

if [[ "$FORCE_NO_CI" == "true" ]]; then
  echo "[merge-and-hook] WARNING: --force-no-ci used for PR #$PR — bypassing CI-status gate!" >&2
  echo "[merge-and-hook] WARNING: This bypass is logged to the audit trail. Use sparingly." >&2
  echo "[merge-and-hook] Bypass reason: $BYPASS_REASON" >&2
  echo "[merge-and-hook] Overriding CI state=${CI_STATUS_STATE:-unknown} at sha=${CI_STATUS_HEAD_SHA:-unknown}: ${CI_STATUS_FAIL_REASON:-none}" >&2
  ci_write_audit "manual_merge_ci_bypass" "$PR" "$CI_STATUS_HEAD_SHA" "$CI_STATUS_FAILING_CHECKS" "$CI_STATUS_RUN_URL" "$BYPASS_REASON"
  _CI_AUDIT_WRITTEN=true
  mc_override ci
  echo "[merge-and-hook] Audit row written: kind=manual_merge_ci_bypass pr=$PR" >&2
elif [[ "$_CI_RC" -eq 2 ]]; then
  # Stand-down, not a pass. CI is switched off at the repo variable, so no
  # check-run can exist for this head and no amount of waiting will change
  # that. We proceed — but this merge carries NO CI signal, and the audit row
  # says exactly that in its own kind so `manual_merge_ci_bypass` keeps
  # meaning "a human overrode a real signal".
  echo "[merge-and-hook] CI gate STOOD DOWN for PR #$PR — repo variable CI_DISABLED is 'true', so CI did not run and there is nothing to verify." >&2
  echo "[merge-and-hook] This merge is NOT CI-verified. Proceeding." >&2
  ci_write_audit "ci_gate_stood_down" "$PR" "$CI_STATUS_HEAD_SHA" "" "" "CI_DISABLED=true — CI did not run, merge proceeding with no CI signal"
  _CI_AUDIT_WRITTEN=true
  echo "[merge-and-hook] Audit row written: kind=ci_gate_stood_down pr=$PR" >&2
elif [[ "$_CI_RC" -eq 3 ]]; then
  # No CI configured on this repo (no workflows, no required checks) and
  # ci.allow_no_ci is true. Not a pass: say so, and record it in its own kind.
  echo "[merge-and-hook] NO CI CONFIGURED for PR #$PR — repo has no workflows or required checks and ci.allow_no_ci is true. This merge is NOT CI-verified. Proceeding." >&2
  ci_write_audit "ci_gate_no_ci" "$PR" "$CI_STATUS_HEAD_SHA" "" "" "no CI configured; ci.allow_no_ci=true — merge proceeding with no CI signal"
  _CI_AUDIT_WRITTEN=true
elif [[ "$_CI_RC" -ne 0 ]]; then
  # D#2339: main moves while we poll, so a branch that was mergeable when Step
  # 0c ran can be conflicting by the time the wait ends. Re-probe once before
  # reporting — otherwise the operator is handed a timeout that is true in form
  # and wrong in substance, which is the misdiagnosis this whole path is about.
  # The timeout wording is deliberately NOT printed on this branch: the cause is
  # the conflict, and naming both would leave the reader to guess which.
  if ! ci_probe_mergeable "$PR" "$_PR_REPO"; then
    # Same rule as the Step 0c refusal above: print the trigger, never a
    # hardcoded field name.
    echo "[merge-and-hook] ERROR: PR #$PR became conflicting while waiting on CI — GitHub now reports it as conflicting via ${CI_MERGE_PROBE_TRIGGER:-unknown trigger} (observed mergeable=${CI_MERGE_MERGEABLE:-unknown}, mergeStateStatus=${CI_MERGE_STATE_STATUS:-unknown}). Refusing to merge." >&2
    ci_report_conflict "$PR" "$_PR_REPO" "${CI_STATUS_HEAD_SHA:-}"
    ci_write_audit "ci_gate_block" "$PR" "$CI_STATUS_HEAD_SHA" "$CI_STATUS_FAILING_CHECKS" "$CI_STATUS_RUN_URL" "branch conflicts with its base — no check-run can register on a conflicting head"
    exit 1
  fi
  # A push during the wait cancels the old commit's runs: say that, if so.
  _require_same_head
  echo "[merge-and-hook] CI-status gate FAILED for PR #$PR: $CI_STATUS_FAIL_REASON" >&2
  [[ -n "$CI_STATUS_FAILING_CHECKS" ]] && echo "[merge-and-hook] failing check(s): $CI_STATUS_FAILING_CHECKS" >&2
  [[ -n "$CI_STATUS_RUN_URL" ]] && echo "[merge-and-hook] run: $CI_STATUS_RUN_URL" >&2
  if [[ -n "$CI_STATUS_FAILING_CHECKS" || "$CI_STATUS_FAIL_REASON" == *"required check absent:"* ]]; then
    echo "[merge-and-hook] Refusing to merge. To fix it, get the checks named above to run and pass on this head (re-run the workflow, or push a fix), then run this again. A check that no longer exists has to be taken off the base branch's required checks on GitHub." >&2
  else
    echo "[merge-and-hook] Refusing to merge. Fix what the reason above says, then run this again." >&2
  fi
  ci_write_audit "ci_gate_block" "$PR" "$CI_STATUS_HEAD_SHA" "$CI_STATUS_FAILING_CHECKS" "$CI_STATUS_RUN_URL" "$CI_STATUS_FAIL_REASON"
  exit 1
else
  _CI_GREEN_SHA="$CI_STATUS_HEAD_SHA"
  echo "[merge-and-hook] CI-status gate passed for PR #$PR at sha=$_CI_GREEN_SHA."
  [[ "$_CI_GREEN_SHA" != "$_HEAD" ]] || mc_pass ci
fi
if [[ -n "$_MERGE_GATE" ]]; then
  mc_gate merge_gate
  _HOOK_RC=0
  # Stdout is the engine's alone (the check's answer, MERGE_HANDOFF).
  ph_run "$TRUSTED_ROOT" "$_MERGE_GATE" "$_PR_REPO" "$PR" "$_HEAD" "${_RESOLVED_DISC:-}" "$PR_PLANE_NAME" </dev/null >&2 || _HOOK_RC=$?
  if [[ "$_HOOK_RC" -ne 0 ]]; then
    echo "[merge-and-hook] ERROR: the project's merge gate refused PR #$PR (exit $_HOOK_RC; 124 = time limit)." >&2
    ci_write_audit "merge_gate_block" "$PR" "$_HEAD" "" "" "project merge gate exit $_HOOK_RC"
    exit 1
  fi
  mc_pass
fi
mc_gate same_head

# ── Step 1: Merge (SHA-pinned, TOCTOU-safe) ───────────────────────────────────
# The merge is of the commit that was checked, or of nothing.
_require_same_head
_MERGE_SHA="$_HEAD"

# ── Dependents check (D#2020) ────────────────────────────────────────────────
# Never delete a branch an open PR is still based on — deletion is what
# closes it (base_ref_deleted -> dependent closed, one second apart in the
# recorded incident). Mechanism lives in pr-dependents.sh; this host owns the
# policy branch and the same errexit-safe guard the merge call below needs,
# for the same reason: this script runs under `set -euo pipefail` (see the
# top of the file, not a line number that will drift on the next edit).
_DELETE_BRANCH_MODE="delete"
_DEP_RC=0
[[ "$CHECK_ONLY" == "true" ]] || pr_dependents_list "$PR" "$_PR_REPO" || _DEP_RC=$?
if [[ "$_DEP_RC" -ne 0 ]]; then
  echo "[merge-and-hook] pr-dependents lookup failed (${PR_DEP_REASON:-unknown reason}) — keeping branch as a precaution, merge proceeds." >&2
  _DELETE_BRANCH_MODE="keep"
elif [[ -n "${PR_DEP_LIST:-}" ]]; then
  pr_dependents_report "$PR" "$_PR_REPO" >&2
  _DELETE_BRANCH_MODE="keep"
fi

# Engine bridge: lane states as closed-shape events. Never changes this script's exit status.
_engine_lane() { timeout 10 bash "$SCRIPT_DIR/engine-emit.sh" merge_lane --pr "$PR" --state "$1" ${_RESOLVED_DISC:+--discussion "$_RESOLVED_DISC"} >/dev/null 2>&1 || true; }
[[ "$CHECK_ONLY" == "true" ]] || _engine_lane queued

# Engine bridge: with cloud_bridge.operate true the cloud must say act or announce for THIS head
# before the squash-merge (scripts/hooks/pre-merge.d/cloud-decide.sh). Exit 3 ask, 4 halted, 5 cloud
# unreachable or unusable. Anything else from the hook counts as 5: this gate fails closed.
# With operate false or absent it changes nothing.
_cloud_decide_gate() {
  local rc=0
  if [[ -f "$SCRIPT_DIR/lib/cloud-merge-gate.sh" ]]; then
    # shellcheck source=lib/cloud-merge-gate.sh
    source "$SCRIPT_DIR/lib/cloud-merge-gate.sh"
    CLOUD_MERGE_GATE_ROOT="$TRUSTED_ROOT" cloud_merge_gate "$PR" "$_MERGE_SHA" "${_RESOLVED_DISC:-}" || rc=$?
  elif grep -qE '"operate"[[:space:]]*:[[:space:]]*(true|"|[^f[:space:]])' "$TRUSTED_ROOT/.autonomous-team/config.json" 2>/dev/null; then
    # The shared helper is missing but the config asks for the cloud gate: refuse rather than skip it.
    echo "cloud unreachable; merge refused (fail-closed)" >&2
    rc=5
    _engine_lane refused
  fi
  if [[ "$rc" -ne 0 ]]; then
    echo "[merge-and-hook] cloud decide refused the merge of PR #$PR (exit $rc)." >&2
    exit "$rc"
  fi
}

# ── --check-only ends here: the last two checks, and no merge ─────────────────
if [[ "$CHECK_ONLY" == "true" ]]; then
  mc_gate cloud_decide
  # Asking the cloud is a write (it records the decision and the team log gets a
  # line), so a check does not ask: with operate on it cannot say ok.
  if ! mc_operate_off "$SCRIPT_DIR/lib" "$TRUSTED_ROOT"; then
    mc_blocked "cloud_bridge.operate is on or cannot be read: the cloud decides only at a real merge, so a check cannot say ok"
  fi
  mc_gate same_head
  _require_same_head
  if ! mc_same_base "$PR" "$_PR_REPO"; then
    echo "[merge-and-hook] ERROR: the base of PR #$PR changed or could not be read, start again." >&2
    exit 1
  fi
  mc_pass
  exit 0
fi
# The project's handoff (a merge queue, say) replaces the merge and nothing else.
# No post-merge hook: whoever merges it later runs that.
if [[ -n "$_HANDOFF" ]]; then
  _cloud_decide_gate
  _require_same_head
  # The queue follows the base's ruleset, and the CI gate above read this base's.
  if ! mc_same_base "$PR" "$_PR_REPO"; then
    echo "[merge-and-hook] ERROR: the base of PR #$PR changed or could not be read, start again." >&2
    exit 1
  fi
  _HOOK_RC=0
  ph_run "$TRUSTED_ROOT" "$_HANDOFF" "$_PR_REPO" "$PR" "$_MERGE_SHA" "${_RESOLVED_DISC:-}" "$PR_PLANE_NAME" </dev/null >&2 || _HOOK_RC=$?
  if [[ "$_HOOK_RC" -eq 0 || "$_HOOK_RC" -eq 3 ]]; then
    ci_write_audit "merge_handoff" "$PR" "$_MERGE_SHA" "" "" "handed to the project's script (exit $_HOOK_RC)"
    echo "[merge-and-hook] PR #$PR at $_MERGE_SHA handed to the project's merge script (exit $_HOOK_RC); not merged here." >&2
    # Only a handoff prints this: the cloud's "ask" also exits 3.
    echo "MERGE_HANDOFF exit=$_HOOK_RC"
    exit "$_HOOK_RC"
  fi
  echo "[merge-and-hook] ERROR: the project's merge handoff refused PR #$PR (exit $_HOOK_RC; 124 = time limit)." >&2
  _engine_lane failed
  exit 1
fi
echo "[merge-and-hook] merging PR #$PR (squash, delete-branch=$([[ "$_DELETE_BRANCH_MODE" == "delete" ]] && echo yes || echo no), sha=$_MERGE_SHA)..."
# Bounded: at most one 409 re-gate retry (two attempts total), never open-ended.
_MERGE_OK=false
for _MERGE_ATTEMPT in 1 2; do
  # `|| _MRC=$?` is load-bearing: `set -euo pipefail` is on (line 32), so a
  # bare `ci_merge_sha_pinned ...` returning non-zero aborts the shell right
  # here -- `_MRC=$?` never runs and neither error branch below can fire. That
  # is exactly the silent `exit 1` this guard fixes, and it also revives the
  # D#1614 409 head-moved retry, which used to abort with exit 9 instead.
  # Do NOT replace this with `set +e`; that would disarm the rest of the file.
  _MRC=0
  _cloud_decide_gate
  ci_merge_sha_pinned "$PR" "$_PR_REPO" "$_MERGE_SHA" "$_DELETE_BRANCH_MODE" || _MRC=$?
  if [[ "$_MRC" -eq 0 ]]; then
    _MERGE_OK=true
    break
  elif [[ "$_MRC" -eq 9 && "$_MERGE_ATTEMPT" -eq 1 ]]; then
    echo "[merge-and-hook] merge returned a head-moved conflict — re-gating once and retrying: $CI_STATUS_FAIL_REASON" >&2
    # The retry is for the same commit only.
    _require_same_head
    # rc=2 is the CI_DISABLED stand-down, not a block — the merge was already
    # allowed to proceed without a CI signal above, and a head move does not
    # turn CI back on.
    _REGATE_RC=0
    check_ci_status "$PR" "$_PR_REPO" || _REGATE_RC=$?
    if [[ "$_REGATE_RC" -ne 0 && "$_REGATE_RC" -ne 2 && "$_REGATE_RC" -ne 3 ]]; then
      echo "[merge-and-hook] CI-status gate FAILED after 409 re-gate for PR #$PR: $CI_STATUS_FAIL_REASON" >&2
      ci_write_audit "ci_gate_block" "$PR" "$_MERGE_SHA" "$CI_STATUS_FAILING_CHECKS" "$CI_STATUS_RUN_URL" "$CI_STATUS_FAIL_REASON"
      exit 1
    fi
  else
    echo "[merge-and-hook] ERROR: merge failed for PR #$PR: $CI_STATUS_FAIL_REASON" >&2
    _engine_lane failed
    if [[ "${CI_STATUS_FAIL_KIND:-}" == "conflict" ]]; then
      # D#2339: this wording used to live inline here, and the pre-wait probe
      # in Step 0c would have been a second place to phrase the same condition.
      # One function, both callers, so an operator meets one message.
      ci_report_conflict "$PR" "$_PR_REPO" "$_MERGE_SHA"
    fi
    exit 1
  fi
done
if [[ "$_MERGE_OK" != "true" ]]; then
  echo "[merge-and-hook] ERROR: merge did not succeed for PR #$PR after re-gate retry." >&2
  _engine_lane failed
  exit 1
fi
echo "[merge-and-hook] PR #$PR merged."
_engine_lane merged

# D#2271 PR-a: no-op when this merge was actually CI-verified or when a
# decline reason was already recorded above; otherwise leaves the fallback
# marker fx_engine/gate_streak.py counts. See ci_note_merge_if_unverified's
# doc comment in ci-status-check.sh.
ci_note_merge_if_unverified "$PR" "$_MERGE_SHA" "$_CI_AUDIT_WRITTEN"

# ── Step 2: Post-merge hook ───────────────────────────────────────────────────
# --plane carries the plane THIS invocation already resolved (D#2563) — the
# merge just happened, so the PR number may now collide with a still-open PR
# on the other plane, and post-merge-hook.sh must act on the plane that was
# actually merged, not re-probe and risk landing on the wrong one.
HOOK_ARGS=(--pr "$PR" --plane "$PR_PLANE_NAME")
if [[ -n "$DISC" ]]; then
  HOOK_ARGS+=(--discussion "$DISC")
fi

echo "[merge-and-hook] running post-merge-hook.sh for PR #$PR (log: $LOG_FILE)"
set +e
bash "$SCRIPT_DIR/post-merge-hook.sh" "${HOOK_ARGS[@]}" 2>&1 | tee "$LOG_FILE" >&2
HOOK_EXIT="${PIPESTATUS[0]}"
set -e

if [[ $HOOK_EXIT -ne 0 ]]; then
  echo "[merge-and-hook] WARNING: post-merge-hook.sh exited $HOOK_EXIT — see $LOG_FILE" >&2
fi

exit "$HOOK_EXIT"
