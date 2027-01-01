#!/usr/bin/env bash
# scripts/lib/ci-status-check.sh — CI-status merge gate (D#1614).
#
# GitHub-native required-status-checks is unavailable on this repo tier (403 —
# needs GitHub Pro). This lib re-implements that gate in our own scripts so a
# red GitHub Actions run is a hard merge block instead of decorative.
#
# Public contract:
#   check_ci_status <pr> <repo> [--wait]
#     0 = every required check-run is present, completed, and green
#     1 = otherwise (fail-closed on any ambiguity)
#     3 = NO CI CONFIGURED on this (non-engine) repo — no workflows, no required
#         checks — and the config key ci.allow_no_ci is true, so the merge may
#         proceed. A distinct, loud state (CI_STATUS_STATE=no_ci), not a pass.
#         With the key false (the default) the same condition returns 1 at
#         once with a message telling the boss how to proceed; it never waits.
#     2 = CI is intentionally OFF — the repo variable CI_DISABLED reads
#         exactly "true", so no check-run can ever appear for this head.
#         This is a STAND-DOWN, not a pass: callers must proceed loudly and
#         record it (ci_gate_stood_down), never treat it as a green signal.
#     Sets on return: CI_STATUS_STATE (pass|fail|skipped|pending|disabled),
#                      CI_STATUS_FAIL_REASON, CI_STATUS_FAILING_CHECKS,
#                      CI_STATUS_RUN_URL, CI_STATUS_HEAD_SHA (head SHA evaluated)
#
#   check_ci_provenance_gate <pr> <repo> <discussion>
#     0 = CI result may be honored
#     1 = either of two cases, both of which require the PR to touch
#         .github/workflows/** (a PR touching none always returns 0):
#           - CI_DISABLED='true' — the gate has stood down, so no check-run can
#             exist to verify a workflow edit. Blocked regardless of provenance
#             (D#1987 SEC-3). Self-removes when the switch goes off.
#           - the PR traces to a provenance:external Discussion and the D#1588
#             intake-approved human gate has not cleared — CI's own
#             self-reported green is not trustworthy here.
#         1 also when the PR's file list cannot be read (fail closed) — with
#         no file list, this gate cannot tell whether the PR touches
#         .github/workflows/** at all, so it cannot safely fall through to 0.
#         1 also when a single `gh pr view --json files,changedFiles` fetch
#         shows the returned `.files` array length does not exactly match
#         the PR's own `changedFiles` total (fail closed, D#2630), when
#         either number is non-numeric, or when `changedFiles` is 0 while
#         `.files` is non-empty — `gh pr view --json files` never paginates
#         past 100 and still exits 0, so a >100-file PR with a
#         `.github/workflows/**` path beyond the cutoff would otherwise read
#         as "no workflow files" instead of "we can't see them all". The two
#         counts are computed from one fetch with jq's `.files | length` (an
#         array count), not by counting lines of printed paths — a path
#         containing a literal newline inflates a line count by one without
#         changing the array length, which let a >100-file PR's truncated
#         100-entry response line up with its own `changedFiles` and pass.
#     Delegates the provenance half to scripts/lib/external_intake_gate.py —
#     does not reinvent it.
#
#   ci_merge_sha_pinned <pr> <repo> <sha> [delete_branch_mode]
#     0 = merged (SHA-pinned via `gh pr merge --match-head-commit`)
#     9 = aborted — head moved since <sha> was evaluated (TOCTOU re-gate needed)
#     1 = merge command failed for any other reason
#     [delete_branch_mode] (D#2020): "delete" (default) or "keep" — pass
#     "keep" to omit --delete-branch, e.g. when scripts/lib/pr-dependents.sh
#     found an open PR based on this branch.
#
#   ci_write_audit <kind> <pr> <head_sha> <failing_checks> <run_url> <reason>
#     Appends one durable JSON line to <state_dir>/audit.jsonl (or
#     $CI_STATUS_TEST_AUDIT_FILE in test mode).
#
#   ci_note_merge_if_unverified <pr> <sha> [audit_already_written]
#     D#2271 PR-a: call once, right after a merge actually succeeds. Writes
#     the CI_GATE_UNVERIFIED_MERGE_KIND fallback row unless CI_STATUS_STATE
#     is "pass" or the caller already wrote its own row for the decline.
#     Feeds fx_engine/gate_streak.py — see the "Gate streak markers" comment
#     below for the full design.
#
# Required check-run name allowlist (D#1608/#1610 incident: a naive per-PR
# subset would have excluded the exact backend job that was red — require the
# whole matrix, every time, by exact name).
#
# Two properties govern what may live in this array. Any addition has to
# re-check both rather than assume them:
#
#   1. It cannot deadlock the gate under the kill switch. check_ci_status
#      reads CI_DISABLED FIRST and returns 2 (stand-down) before _ci_evaluate
#      is ever called, so this array is not consulted at all on that path —
#      the ci_gate_stood_down row is written without the required set being
#      read. A name added here therefore cannot make the gate impossible to
#      stand down.
#   2. A check that does not produce a green result is a hard block rather
#      than a hang — loud, and diagnosable from the run — in both of its
#      shapes: never registered at all lands in `missing`, and registered with
#      `conclusion: skipped` lands in `did_not_run` (D#1987). Both print
#      STATUS=fail. So the job carrying this name must actually RUN and
#      SUCCEED on every head it gates, on every repository this gate runs
#      against — not merely register something.
#
# D#1989 added "open-source export audit" and D#2456 took it back out, and the
# reason is property 2 read the other way round. Property 2 was satisfied by
# that job's per-repository conditions all being step-level, so the job always
# ran and always concluded — but on the plane where PRs actually merge every
# one of those steps skipped, and a job whose steps all skip concludes
# `success`. Measured, run 34048489210: `success` in 5 seconds with all six
# verifying steps skipped. So the required list carried a fifth name whose
# green was guaranteed and meant nothing.
#
# Note that was NOT the hole D#1987 closed a few commits earlier, and the two
# must not be conflated: D#1987 catches a check-run whose *conclusion* is
# `skipped`. This job's conclusion was `success` — skipped steps, successful
# job — so it was never in reach of that fix and the accept-set tightening
# would never have turned it red.
#
# A required name that can never block is not a harmless one. It reads to
# every later reader as a verified property, and that is the more expensive
# failure: a missing check is a gap and invites a look, a missing check with a
# green tick does not. So ci.yml's export-audit job now carries that
# repository condition on the job's own `if:` instead of on its steps.
#
# What that produces, measured on run 34067010184 rather than assumed: the job
# is skipped and GitHub registers a check-run for it with `conclusion:
# skipped`. Not absent — the change was planned expecting absent, and absent
# is not what GitHub does for a job-level `if:` here. `skipped` is still the
# honest answer where `success` was the dishonest one, and it is now inside
# D#1987's reach rather than outside it.
#
# Which is exactly why the two edits are ONE change and must never be split.
# Leave the name in this array while that job skips and every head here lands
# in `did_not_run`: STATUS=skipped, exit 1, a repo-wide merge outage.
# tests/test_ci_status_check.sh CS-17 and CS-21 pin both halves, and CS-21
# covers both the skipped shape (what actually happens) and the absent shape
# (what was predicted, and what a later deletion of the job would produce).
#
# D#2318: a `preflight` job (running the always-on gates and failing if any of
# them self-skips) and a `publish-denylist` job had both been live on this
# workflow for some time, verified green/red by their own reviewers, but
# neither name had been added here — the array lives outside the file scope
# those PRs were frozen to. A red run of either was visible on the PR and
# blocked nothing. Two more jobs in pr-gates.yml (`pr-link-policy`,
# `pr-mutation-evidence`) carry the identical gap and the identical
# CI_DISABLED-only condition, so this pass measured all four rather than
# stopping at the two named in the finding.
#
# Names below are the byte-exact *reported* names, quoted from a real PR's
# check-run list (`gh pr checks <N>`), not the job *key* — the two differ for
# every addition here (`preflight` -> "preflight (always-on gates)";
# `publish-denylist` -> "publish denylist"; `pr-link-policy` -> "PR link
# policy"; `pr-mutation-evidence` -> "PR mutation evidence"). Measured on
# fulcrumaxe/fulcrumaxe PR #151 (run 34510685375 / 34510685395): all four
# report `success`, and none carries any condition beyond the
# `vars.CI_DISABLED != 'true'` kill switch every already-required job also
# carries — so property 2 above holds for each of them the same way it holds
# for `tui`/`dashboard`/`ts-backend`/`backend (import-smoke)`, and none of
# them can register the skipped-steps-concludes-success shape that made
# "open-source export audit" unsafe to require.
#
# `pr-link-policy` and `pr-mutation-evidence` were promoted, not just
# audited, because the measurement said to: both concluded `success` on all
# of the last 10 merged code-plane PRs at the time of this change (#142-151),
# so the "promote only what passed on all 10" rule this array's own governing
# properties call for applies to them the same as to the other two.
#
# ── Required-vs-advisory audit (D#2318) ─────────────────────────────────────
# One row per job across .github/workflows/ci.yml and pr-gates.yml, the two
# workflow files this repo's PR gate reads:
#
#   job key              | reported name                | status   | reason
#   ----------------------+-------------------------------+----------+-------------------------------------------
#   build-test (matrix)  | tui, dashboard, ts-backend    | required | job-level `if: CI_DISABLED != 'true'` only; no per-repo condition
#   backend               | backend (import-smoke)       | required | job-level `if: CI_DISABLED != 'true'` only; no per-repo condition
#   preflight             | preflight (always-on gates)  | required | same condition as above; added D#2318
#   publish-denylist      | publish denylist             | required | same condition as above; added D#2318, ordered first among the D#2318 additions (irreversibility: a publish cannot be undone by a follow-up PR)
#   pr-link-policy        | PR link policy                | required | same condition as above; added D#2318 after measuring 10/10 pass on the last 10 merged code-plane PRs (#142-151)
#   pr-mutation-evidence  | PR mutation evidence          | required | same condition as above; added D#2318 after measuring 10/10 pass on the last 10 merged code-plane PRs (#142-151)
#   bootstrap-suite       | bootstrap-suite (loop-bootstrap) | required | same condition as above; split out of `backend (import-smoke)` so that job keeps its 10-minute cap, and required so a red suite still blocks the merge gate
#   install-layouts       | install-layouts (both layouts) | required | same condition as above; installs the engine into a scratch repo in layout 1 and layout 2 and smoke-tests each, required so a change that breaks layout 2 cannot merge on green
#   export-audit          | open-source export audit     | advisory | job-level `if:` additionally requires `github.repository == 'autonomous-agent-7/fulcrumaxe'` (the private repo); on the code plane, where PRs actually merge, that condition is false and the job concludes `skipped`, not absent — requiring it here would block every merge on this repo (D#2456)
#
# Do not promote `open-source export audit` on the strength of its `success`
# runs elsewhere: the condition that keeps it out is a property of the job
# (it cannot conclude anything but `skipped` on this plane), not a pass rate
# that a later measurement could improve.
CI_REQUIRED_CHECKS=("tui" "dashboard" "ts-backend" "backend (import-smoke)" "publish denylist" "preflight (always-on gates)" "PR link policy" "PR mutation evidence" "bootstrap-suite (loop-bootstrap)" "install-layouts (both layouts)")


# ── Where the required set comes from (bug 75) ─────────────────────────────
# CI_REQUIRED_CHECKS above is the ENGINE REPO's own CI. It is required only
# when the repo being merged is the engine repo. On any other repo (a customer
# install) the required set comes from, in order:
#   1. branch protection / rulesets on the PR's base branch, where readable;
#   2. otherwise the github-actions check-runs that actually exist on the head
#      (names whose every run was `skipped` are not counted — a job its own
#      `if:` skipped is not a requirement);
#   3. otherwise, if the repo has no active workflow at all: "no CI configured".
#      CI_STATUS_STATE=no_ci. Proceeds (rc 3) only when .autonomous-team/
#      config.json has {"ci": {"allow_no_ci": true}}; default false => rc 1
#      immediately, no wait.
# Only github-actions check-runs are read (the trust filter in the evaluator
# is unchanged), so a protection context supplied by another app reads as absent.
# A project may name its own set instead: config.json {"ci": {"required_checks":
# ["job name", ...]}}, read from the same trusted checkout as allow_no_ci. It
# then stands in for 2 and 3 (and for the list above on the engine repo);
# contexts branch protection requires are added to it, never dropped. A value
# that is not a non-empty list of names fails the merge.
# shellcheck source=scripts/lib/engine-identity.sh
unset FX_ENGINE_REPOS
_ci_identity="$(dirname "${BASH_SOURCE[0]}")/engine-identity.sh"
if [ -r "$_ci_identity" ]; then
  # Written out, so test fixtures that stage sourced libraries find it.
  source "$(dirname "${BASH_SOURCE[0]}")/engine-identity.sh" || true
fi
if [ -z "${FX_ENGINE_REPOS+x}" ] || [ -z "${FX_ENGINE_REPOS[0]:-}" ]; then
  # The reason can end up in a PR comment, so it carries no local path.
  CI_STATUS_FAIL_REASON="scripts/lib/engine-identity.sh is missing or names no repository: the engine is only half installed. Run the update again."
  echo "ci-status-check: ${CI_STATUS_FAIL_REASON}" >&2
  return 1 2>/dev/null || exit 1
fi
CI_ENGINE_REPOS=("${FX_ENGINE_REPOS[@]}")
CI_REQUIRED_SOURCE=""
CI_REQUIRED_SET=()
# 1 only when the caller hands the merge to the project's queue script
# (merge-and-hook.sh sets it). Cleared here so the environment cannot.
CI_STATUS_QUEUE_HANDOFF=""
CI_LEFT_TO_QUEUE=()

_ci_is_engine_repo() {
  local repo r
  repo="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  for r in "${CI_ENGINE_REPOS[@]}"; do [ "$repo" = "$r" ] && return 0; done
  if [ "${CI_STATUS_TEST_MODE:-}" = "1" ]; then
    for r in ${CI_ENGINE_REPOS_EXTRA:-}; do [ "$repo" = "$r" ] && return 0; done
  fi
  return 1
}

# A branch name as one URL path segment.
_ci_url_ref() { python3 -c 'import sys, urllib.parse; sys.stdout.write(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }

# Echoes required context names (one per line) from branch protection and from
# rulesets on <branch>; returns 1 when neither yields any name (or neither is
# readable — 403/404 both mean "not available to us", fall through to step 2).
# With <classic-file>, the branch protection (not ruleset) names of this one read
# are written there under a first line "read". A 404 can also mean "may not see
# it", so the branch itself is then read: "none" only when it says enforcement is
# off and lists no context. Whatever cannot be told writes nothing, so no caller
# takes it for "none".
_ci_protection_required_checks() {
  local repo="$1" branch="$2" classic="${3:-}" out="" ref
  [ -n "$branch" ] || return 1
  local a b seen level err="${3:+$3.err}"
  ref="$(_ci_url_ref "$branch")" || return 1
  if a="$(gh api "repos/${repo}/branches/${ref}/protection/required_status_checks" \
        --jq '([.contexts[]?] + [.checks[]?.context])[]' 2>"${err:-/dev/null}")"; then
    [ -z "$classic" ] || printf 'read\n%s\n' "$a" > "$classic"
  else
    a=""
    if [ -n "$classic" ] && grep -q 'HTTP 404' "$err" &&
       seen="$(gh api "repos/${repo}/branches/${ref}" --jq '.protection.required_status_checks
          | select((.enforcement_level | type) == "string" and (.contexts | type) == "array")
          | .enforcement_level, .contexts[], .checks[]?.context' 2>/dev/null)" && [ -n "$seen" ]; then
      level="${seen%%$'\n'*}"
      [ "$seen" = "$level" ] || a="${seen#*$'\n'}"
      [ "$level" != off ] && [ -z "$a" ] || printf 'read\n%s\n' "$a" > "$classic"
    fi
  fi
  b="$(gh api "repos/${repo}/rules/branches/${ref}" \
        --jq '.[]? | select(.type=="required_status_checks") | .parameters.required_status_checks[]?.context' 2>/dev/null)" || b=""
  out="$(printf '%s\n%s\n' "$a" "$b" | sed '/^$/d' | sort -u)"
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# ── The generated pipeline (fulcrumaxe-ci) ──────────────────────────────────
# scripts/lib/customer-ci-workflow.py writes this workflow into a customer repo
# that had none. When the PR's BASE branch carries it, its job is required in
# every non-engine mode below: otherwise a PR on a "ran"-mode repo could pass
# simply because that job never ran. The file is read from the base branch,
# never from the PR head, so a PR cannot declare the requirement away.
# The name is the job's own `name:` (a check-run is named after it), kept in
# step with customer-ci-workflow.py CHECK_NAME.
CI_GENERATED_WORKFLOW=".github/workflows/fulcrumaxe-ci.yml"
CI_GENERATED_CHECK="fulcrumaxe-ci / test"
CI_GENERATED_HINT="the generated pipeline (${CI_GENERATED_CHECK}) has not reported for this head; likely causes: GitHub Actions is disabled on the repo, the repo is out of Actions minutes, or ${CI_GENERATED_WORKFLOW} is missing on the PR head"

# rc 0 = the base branch has the generated workflow; rc 1 = it does not (404);
# rc 2 = cannot tell (any other failure) -- the caller fails closed.
_ci_base_has_generated_workflow() {
  local repo="$1" base="$2" out
  [ -n "$base" ] || return 1
  local ref
  ref="$(python3 -c 'import sys, urllib.parse; sys.stdout.write(urllib.parse.quote(sys.argv[1], safe=""))' "$base")" || return 2
  out="$(gh api "repos/${repo}/contents/${CI_GENERATED_WORKFLOW}?ref=${ref}" --jq .path 2>&1)" && return 0
  case "$out" in
    *"HTTP 404"*|*"Not Found"*) return 1 ;;
  esac
  return 2
}

# Adds the generated job to CI_REQUIRED_SET when the base has the workflow.
# rc 1 (state pending, reason set) when that job has not registered a check-run
# for this head: it may still be queued, and a PR must not pass without it.
_ci_require_generated() {
  local gen="$1" ran="$2" n
  [ "$gen" = 1 ] || return 0
  for n in "${CI_REQUIRED_SET[@]}"; do [ "$n" = "$CI_GENERATED_CHECK" ] && return 0; done
  CI_REQUIRED_SET+=("$CI_GENERATED_CHECK")
  # Required now, so it is no longer one of the contexts left to the queue.
  local left=()
  for n in ${CI_LEFT_TO_QUEUE[@]+"${CI_LEFT_TO_QUEUE[@]}"}; do
    [ "$n" = "$CI_GENERATED_CHECK" ] || left+=("$n")
  done
  CI_LEFT_TO_QUEUE=(${left[@]+"${left[@]}"})
  if ! printf '%s\n' "$ran" | grep -qxF -- "$CI_GENERATED_CHECK"; then
    CI_REQUIRED_SOURCE="pending"
    CI_STATUS_FAIL_REASON="$CI_GENERATED_HINT"
    return 1
  fi
  return 0
}

_ci_config_file() {
  # The project's main checkout, not the engine's folder (layout 2) and not a
  # worktree's copy: these settings decide what a merge needs.
  local root
  root="$(unset FX_ENGINE_DIR FX_PROJECT_ROOT FX_LAYOUT; source "$_CI_LIB_DIR/project-root.sh" 2>/dev/null && fx_trusted_main_root 2>/dev/null)" || root=""
  local cfg="${root:-$_CI_REPO_ROOT}/.autonomous-team/config.json"
  if [ "${CI_STATUS_TEST_MODE:-}" = "1" ] && [ -n "${CI_STATUS_CONFIG_FILE:-}" ]; then
    cfg="$CI_STATUS_CONFIG_FILE"
  fi
  printf '%s' "$cfg"
}

# The project's own required check names, one a line. rc 0 = named; rc 1 = the
# project names none; rc 2 = it cannot be told, or the value is not usable.
_ci_configured_checks() {
  local cfg rc=0
  cfg="$(_ci_config_file)"
  [ -e "$cfg" ] || return 1
  python3 -c '
import json, sys
try:
    data = json.load(open(sys.argv[1]))
    ci = data.get("ci")
    if ci is None or (isinstance(ci, dict) and "required_checks" not in ci):
        sys.exit(3)
    names = ci["required_checks"]
    if not (isinstance(names, list) and names and all(
            isinstance(n, str) and n.strip() and "\n" not in n for n in names)):
        sys.exit(2)
except Exception:
    sys.exit(2)
print("\n".join(names))
' "$cfg" 2>/dev/null || rc=$?
  case "$rc" in
    0) return 0 ;;
    3) return 1 ;;
    *) return 2 ;;
  esac
}

_ci_allow_no_ci() {
  local cfg
  cfg="$(_ci_config_file)"
  [ -f "$cfg" ] || return 1
  python3 -c '
import json, sys
try:
    v = (json.load(open(sys.argv[1])).get("ci") or {}).get("allow_no_ci")
except Exception:
    v = None
sys.exit(0 if v is True else 1)
' "$cfg" 2>/dev/null
}

# Names of github-actions check-runs on the head. A job whose runs all
# concluded `skipped` stays in the set, so the evaluator reports it as "did not
# run" (SEC-2, D#1987) instead of passing on the jobs that are left.
# Reads the check-runs JSON on stdin.
_ci_ran_check_names() {
  python3 -c '
import json, sys
raw = sys.stdin.read()
try:
    runs = json.loads(raw) if raw.strip() else []
except Exception:
    runs = []
if isinstance(runs, dict):
    runs = runs.get("check_runs", [])
by = {}
for r in runs:
    if isinstance(r, dict) and (r.get("app") or {}).get("slug") == "github-actions" and r.get("name"):
        by.setdefault(r["name"], []).append(r)
for n in by:
    # A name with a newline or NUL cannot be carried safely through bash and
    # must not be silently dropped: emit a name that never matches a real
    # check-run so the gate reports it absent and blocks.
    print("<unsafe check-run name>" if ("\n" in n or "\r" in n or "\0" in n) else n)
' 2>/dev/null
}

# Ran-mode guard: does the PR touch .github/workflows/ — as a new path OR as
# the path a rename moved a file out of? `gh pr view --json files` carries no
# previous path, so this reads REST pulls/<n>/files (paginated), which has
# `filename`, `previous_filename` and `status`. rc 0 = clean. rc 1 = edits
# workflows, or cannot tell (message on stdout); fails closed on a rename with
# no readable previous_filename and on a listing shorter than changed_files.
_ci_pr_workflow_edit() {
  local pr="$1" repo="$2" listing total
  # No filename ever reaches bash: jq does the matching and counting and each
  # page emits one line of three plain integers: files listed, files whose
  # filename or previous_filename is under .github/workflows/, and renames
  # with no previous_filename. A crafted filename (newline, 0x1f, tab) cannot
  # change what bash sees.
  listing="$(gh api --paginate "repos/${repo}/pulls/${pr}/files?per_page=100" \
    --jq '"\(length) \([.[] | select(((.filename // "")|startswith(".github/workflows/")) or ((.previous_filename // "")|startswith(".github/workflows/")))] | length) \([.[] | select(.status=="renamed" and ((.previous_filename // "") == ""))] | length)"' 2>/dev/null)" || {
    echo "could not read the PR's file list; cannot tell whether it edits CI workflows on a repo without branch protection — failing closed"
    return 1
  }
  total="$(gh pr view "$pr" --repo "$repo" --json changedFiles --jq .changedFiles 2>/dev/null)" || total=""
  case "$total" in ''|*[!0-9]*)
    echo "could not read the PR's changed-file count; cannot tell whether it edits CI workflows on a repo without branch protection — failing closed"
    return 1 ;;
  esac
  local n=0 hit=0 bad=0 line l h r extra
  while IFS= read -r line; do
    if ! [[ "$line" =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]]; then
      echo "unexpected file-list response while checking for CI workflow edits — failing closed"
      return 1
    fi
    read -r l h r extra <<< "$line"
    n=$((n + l)); hit=$((hit + h)); bad=$((bad + r))
  done <<< "$listing"
  if [ "$hit" -gt 0 ]; then
    echo "this PR edits CI workflows on a repo without branch protection, so its own checks prove nothing about the edit. Add branch protection with required checks to the base branch, or have a person read the change and merge it on GitHub"
    return 1
  fi
  if [ "$bad" -gt 0 ] || [ "$n" -lt "$total" ]; then
    echo "the PR's file list is incomplete (${n} of ${total} files, or a rename without its previous path); cannot tell whether it edits CI workflows on a repo without branch protection — failing closed"
    return 1
  fi
  return 0
}

# Echoes the number of github-actions workflow runs for <sha> that are not
# completed. Paginated; rc 1 (message on stdout) when unreadable or when fewer
# runs were listed than total_count.
_ci_inflight_runs() {
  local repo="$1" sha="$2" out
  # One line per page: "<total_count> <runs listed on this page> <not completed>".
  out="$(gh api --paginate "repos/${repo}/actions/runs?head_sha=${sha}&per_page=100" \
    --jq '"\(.total_count // 0) \((.workflow_runs // []) | length) \([(.workflow_runs // [])[] | select(.status != "completed")] | length)"' 2>/dev/null)" || {
    echo "could not read the workflow runs for this head and no required checks are configured — failing closed"
    return 1
  }
  local total=0 listed=0 pending=0 line t l p extra
  while IFS= read -r line; do
    if ! [[ "$line" =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]]; then
      echo "unexpected workflow-run response for this head — failing closed"
      return 1
    fi
    read -r t l p extra <<< "$line"
    [ "$t" -gt "$total" ] && total="$t"
    listed=$((listed + l)); pending=$((pending + p))
  done <<< "$out"
  if [ "$listed" -lt "$total" ]; then
    echo "workflow run list for this head is incomplete (${listed} of ${total}) — failing closed"
    return 1
  fi
  printf '%s' "$pending"
}

# ── A merge handed to GitHub's merge queue ──────────────────────────────────
# The queue enforces the ruleset's own required list, and some of its contexts
# can only report there. With a handoff, the ruleset having the queue, and the
# project's ci.required_checks committed on the default branch, the project's
# list is what has to be green here. Every other context the ruleset asks for
# refuses when it is red, cancelled, skipped or neutral; only an absent or
# running one is left to the queue, and named. Anything that cannot be told keeps
# the full set.

# rc 0 = <branch>'s rulesets have a merge queue (read now).
_ci_has_merge_queue() {
  local repo="$1" branch="$2" out
  [ -n "$branch" ] || return 1
  out="$(gh api "repos/${repo}/rules/branches/$(_ci_url_ref "$branch")" --jq '.[]? | select(.type=="merge_queue") | .type' 2>/dev/null)" || return 1
  [ -n "$out" ]
}

# rc 0 = the default branch, as last fetched, holds the same required_checks
# names as <names> (one a line).
_ci_checks_committed() {
  local names="$1" cfg root ref
  cfg="$(_ci_config_file)"
  root="${cfg%/.autonomous-team/config.json}"
  [ "$root" != "$cfg" ] || return 1
  for ref in origin/HEAD origin/main origin/master ""; do
    [ -z "$ref" ] || ! git -C "$root" rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1 || break
  done
  [ -n "$ref" ] || return 1
  git -C "$root" show "$ref:.autonomous-team/config.json" 2>/dev/null | python3 -c '
import json, sys
try:
    names = json.load(sys.stdin)["ci"]["required_checks"]
    here = sys.argv[1].split("\n")
    ok = isinstance(names, list) and bool(names) and set(names) == set(here)
except Exception:
    ok = False
sys.exit(0 if ok else 1)
' "$names"
}

# After the required set passed: look at what was left to the queue. rc 0 = each
# is absent, running or green (they are named); rc 1 = refuse, reason set. A
# skipped one refuses too: GitHub counts it as passed. Check runs of
# any app, each app's by the evaluator's own newest-run rule, and commit
# statuses; unreadable refuses.
_ci_check_left_to_queue() {
  local repo="$1" sha="$2" runs statuses out red=""
  [ "${#CI_LEFT_TO_QUEUE[@]}" -gt 0 ] || return 0
  runs="$(_ci_gh api --paginate "repos/${repo}/commits/${sha}/check-runs?per_page=100" --jq '.check_runs[]' 2>/dev/null)" &&
    statuses="$(_ci_gh api --paginate "repos/${repo}/commits/${sha}/statuses?per_page=100" --jq '.[]' 2>/dev/null)" || {
    CI_STATUS_FAIL_REASON="could not read the check runs and commit statuses of this head for the contexts left to the queue — failing closed"
    return 1
  }
  out="$(printf '%s' "$runs" | python3 -c "$_CI_EVAL_PY" left "${CI_LEFT_TO_QUEUE[@]}")" || out=""
  case $'\n'"$out"$'\n' in
    *$'\nSTATUS=pass\n'*) ;;
    *$'\nSTATUS=fail\n'*) red="$(sed -n 's/^FAILING=//p' <<< "$out")" ;;
  esac
  if [[ $'\n'"$out"$'\n' != *$'\nSTATUS=pass\n'* && -z "$red" ]]; then
    CI_STATUS_FAIL_REASON="could not parse the check runs of this head — failing closed"
    return 1
  fi
  out="$(printf '%s' "$statuses" | python3 -c '
import json, sys
try:
    text, dec, i, seen, red = sys.stdin.read(), json.JSONDecoder(), 0, set(), []
    while True:
        while i < len(text) and text[i].isspace():
            i += 1
        if i == len(text):
            break
        st, i = dec.raw_decode(text, i)
        ctx = st.get("context")
        if ctx not in seen:  # newest first: the first of a context counts
            seen.add(ctx)
            if st.get("state") in ("failure", "error") and ctx in sys.argv[1:]:
                red.append(ctx)
    print("OK" + ",".join(red))
except Exception:
    print("UNREADABLE")
' "${CI_LEFT_TO_QUEUE[@]}")" || out="UNREADABLE"
  if [[ "$out" != OK* ]]; then
    CI_STATUS_FAIL_REASON="could not parse the commit statuses of this head — failing closed"
    return 1
  fi
  [ "$out" = OK ] || red="${red:+$red,}${out#OK}"
  if [ -n "$red" ]; then
    CI_STATUS_FAIL_REASON="required check(s) red, cancelled or skipped on this head: ${red}"
    CI_STATUS_FAILING_CHECKS="$red"
    return 1
  fi
  local joined
  joined="$(printf '%s, ' "${CI_LEFT_TO_QUEUE[@]}")"
  echo "[ci-status] left to GitHub's queue: ${joined%, }" >&2
}

# Sets CI_REQUIRED_SOURCE (config|engine|protection|ran|none|pending) and CI_REQUIRED_SET.
# rc 0 = a set was resolved; rc 1 = fail (CI_STATUS_FAIL_REASON set);
# rc 4 = nothing to evaluate yet (workflows exist, no check-runs yet — retry).
_ci_resolve_required() {
  local pr="$1" repo="$2" raw="$3" sha="${4:-}"
  CI_REQUIRED_SET=()
  CI_LEFT_TO_QUEUE=()
  CI_STATUS_FAIL_REASON=""
  # Test seam: a mocked check-run list (CI_STATUS_OVERRIDE_<pr>, test mode only)
  # models the engine's own CI, so suites that drive the gate with fixture
  # runs under arbitrary slugs keep getting the engine's required set.
  local _mock_var="CI_STATUS_OVERRIDE_${pr}"
  local configured="" crc=0
  configured="$(_ci_configured_checks)" || crc=$?
  if [ "$crc" = 2 ]; then
    CI_STATUS_FAIL_REASON="ci.required_checks in .autonomous-team/config.json is not a non-empty list of check names (or the file cannot be read) — failing closed"
    return 1
  fi
  if [ "$crc" = 1 ] && { _ci_is_engine_repo "$repo" || { [ "${CI_STATUS_TEST_MODE:-}" = "1" ] && [ -n "${!_mock_var:-}" ]; }; }; then
    CI_REQUIRED_SOURCE="engine"
    CI_REQUIRED_SET=("${CI_REQUIRED_CHECKS[@]}")
    return 0
  fi
  local base names gen=0 grc=0 ran
  base="$(gh pr view "$pr" --repo "$repo" --json baseRefName --jq .baseRefName 2>/dev/null)" || base=""
  _ci_base_has_generated_workflow "$repo" "$base" || grc=$?
  case "$grc" in
    0) gen=1 ;;
    1) ;;
    *)
      CI_STATUS_FAIL_REASON="could not read ${CI_GENERATED_WORKFLOW} on the base branch to see whether the generated pipeline is required — failing closed"
      return 1 ;;
  esac
  ran="$(printf '%s' "$raw" | _ci_ran_check_names)"
  if [ "$gen" = 1 ]; then
    # A PR that edits workflows could rewrite the generated job to pass.
    local gwf
    gwf="$(_ci_pr_workflow_edit "$pr" "$repo")" || {
      case "$gwf" in
        *"edits CI workflows"*)
          CI_STATUS_FAIL_REASON="base has the engine's generated CI workflow; a PR that edits workflows has to be read and merged by a person on GitHub, or add branch protection with required checks" ;;
        *)
          CI_STATUS_FAIL_REASON="base has the engine's generated CI workflow, so workflow edits are checked: ${gwf}" ;;
      esac
      return 1
    }
  fi
  if [ "$crc" = 0 ]; then
    local protected="" classic=""
    [ "${CI_STATUS_QUEUE_HANDOFF:-}" != "1" ] || classic="$(mktemp)" || classic=""
    if ! protected="$(_ci_protection_required_checks "$repo" "$base" "$classic")"; then
      # Without branch protection a named check comes from the PR's own
      # workflow files, so an edit to them is refused as it is without the list.
      protected=""
      [ -z "$classic" ] || rm -f "$classic" "$classic.err"
      local edited
      edited="$(_ci_pr_workflow_edit "$pr" "$repo")" || {
        CI_STATUS_FAIL_REASON="$edited"
        return 1
      }
    fi
    CI_REQUIRED_SOURCE="config"
    local asked="$protected"
    if [ -n "$classic" ] && [ -n "$protected" ] && [ "$(head -n 1 "$classic")" = read ] &&
       _ci_has_merge_queue "$repo" "$base" && _ci_checks_committed "$configured"; then
      asked="$(tail -n +2 "$classic")"
      mapfile -t CI_LEFT_TO_QUEUE < <(printf '%s\n' "$protected" |
        grep -vxF -f <(printf '%s\n%s\n' "$configured" "$asked" | sed '/^$/d'))
    fi
    [ -z "$classic" ] || rm -f "$classic" "$classic.err"
    mapfile -t CI_REQUIRED_SET < <(printf '%s\n%s\n' "$configured" "$asked" | awk 'NF && !seen[$0]++')
    _ci_require_generated "$gen" "$ran" || return 4
    return 0
  fi
  if names="$(_ci_protection_required_checks "$repo" "$base")"; then
    CI_REQUIRED_SOURCE="protection"
    mapfile -t CI_REQUIRED_SET <<< "$names"
    _ci_require_generated "$gen" "$ran" || return 4
    return 0
  fi
  names="$ran"
  if [ -z "$names" ] && [ "$gen" = 1 ]; then
    # Workflows exist (the generated one) but nothing has reported for this head.
    CI_REQUIRED_SOURCE="pending"
    CI_STATUS_FAIL_REASON="$CI_GENERATED_HINT"
    return 4
  fi
  if [ -n "$names" ]; then
  # "ran" mode from here: the set is whatever registered, so first make sure
  # that cannot be gamed by the PR or by a not-yet-registered check.
  local wfmsg
  wfmsg="$(_ci_pr_workflow_edit "$pr" "$repo")" || {
    CI_STATUS_FAIL_REASON="$wfmsg"
    return 1
  }
  local inflight
  inflight="$(_ci_inflight_runs "$repo" "$sha")" || {
    CI_STATUS_FAIL_REASON="$inflight"
    return 1
  }
  if [ "$inflight" != "0" ]; then
    CI_REQUIRED_SOURCE="pending"
    CI_STATUS_FAIL_REASON="${inflight} workflow run(s) for this head have not completed (queued, in progress, waiting for approval or held by concurrency)"
    return 4
  fi
    CI_REQUIRED_SOURCE="ran"
    mapfile -t CI_REQUIRED_SET <<< "$names"
    _ci_require_generated "$gen" "$ran" || return 4
    return 0
  fi
  local wf
  wf="$(gh api "repos/${repo}/actions/workflows" --jq '[.workflows[]? | select(.state=="active")] | length' 2>/dev/null)" || wf=""
  case "$wf" in
    0)
      CI_REQUIRED_SOURCE="none"
      return 0 ;;
    ''|*[!0-9]*)
      CI_STATUS_FAIL_REASON="could not read the repo's workflow list and no required checks are configured — failing closed"
      return 1 ;;
  esac
  CI_REQUIRED_SOURCE="pending"
  return 4
}

# ── Gate streak markers (D#2271 PR-a) ───────────────────────────────────────
# 138 ci_gate_stood_down rows sat in the audit trail for two weeks, each one
# correct and each one identical — a signal that fires every time and blocks
# nothing is indistinguishable from no signal at all. fx_engine/gate_streak.py
# turns the trail into one escalating number instead: merges since the CI
# gate last verified something for real. This lib is where both halves of
# that number get written.
#
# CI_GATE_VERIFIED_KIND: written on the ONE branch below that means a
# required check-run was actually read and found green. Every caller that
# reaches STATUS=pass gets this "for free" — nothing at either call site
# needs to know this kind's name, which is the whole point: the reader
# (fx_engine/gate_streak.py) resets its count on this kind and increments on
# every other kind-bearing row, so a future bypass — named or not — cannot
# evade the count without also faking a verified result, which is a lie
# visible in review rather than a forgotten registration.
CI_GATE_VERIFIED_KIND="ci_gate_verified"
# CI_GATE_UNVERIFIED_MERGE_KIND: the fallback half. Written by
# ci_note_merge_if_unverified (below) only when a merge actually proceeds
# without CI_STATUS_STATE having reached "pass" AND without the caller
# having already written its own row documenting why (ci_gate_stood_down,
# manual_merge_ci_bypass, or anything invented later). A bypass that merges
# and writes nothing of its own still leaves this row behind — there is no
# name to register to avoid it, because this call site does not check names
# at all, only whether a row already exists for this merge.
CI_GATE_UNVERIFIED_MERGE_KIND="ci_gate_unverified_merge"

# gh pr checks --json does not expose app.slug (confirmed: `gh pr checks
# --help` JSON FIELDS list has no app/slug field on gh 2.93). The commits/
# {sha}/check-runs REST endpoint does, so this lib uses that endpoint as its
# single source of truth for both the matrix rule and the trust filter —
# per the Spec's documented fallback choice.
CI_MAX_WAIT_SECONDS="${CI_MAX_WAIT_SECONDS:-1200}"
CI_POLL_INTERVAL="${CI_POLL_INTERVAL:-25}"
# How long every pending check must have stayed `queued` before the wait loop
# says that nothing is picking the jobs up. A message only.
CI_QUEUED_WARN_SECONDS="${CI_QUEUED_WARN_SECONDS:-300}"

CI_STATUS_FAIL_REASON=""
CI_STATUS_FAILING_CHECKS=""
CI_STATUS_RUN_URL=""
CI_STATUS_HEAD_SHA=""
# Outcome of the last check_ci_status call as a token, so callers branch on a
# string instead of an exit code alone:
#   pass | fail | skipped | pending | disabled.
# `disabled` is deliberately NOT a value any check-run input can produce — it
# is derived only from the repo variable (see _ci_kill_switch_state).
# `skipped` (D#1987) is its opposite number: derived ONLY from check-run
# conclusions and never from the variable. Three causes that used to collapse
# into two strings now have one each — the check went red (`fail`), the check
# is missing (`fail`, "required check absent"), and the check did not run
# (`skipped`, "required check(s) did not run") — because they are three
# different operator actions. `skipped` returns exit 1 like `fail`; the token
# is what distinguishes them, not the code.
CI_STATUS_STATE=""
# Coarse classification of the last merge failure, so callers branch on a token
# instead of grepping prose: conflict | head-moved | permissions | api | unknown.
CI_STATUS_FAIL_KIND=""
# Best-effort conflicting-path list (see ci_conflicting_files). When the list
# cannot be computed, CI_CONFLICT_FILES is empty and CI_CONFLICT_FILES_REASON
# says why -- callers MUST print the reason rather than omitting the list.
CI_CONFLICT_FILES=""
CI_CONFLICT_FILES_REASON=""

# Outcome of the last ci_probe_mergeable call, as a token so callers branch on
# a string rather than an exit code alone: conflicting | clear | unknown.
CI_MERGE_PROBE=""
# The raw mergeStateStatus GitHub reported, for the operator's benefit. It is
# NOT on its own what a refusal is decided on -- see ci_probe_mergeable for
# which states mean what.
CI_MERGE_STATE_STATUS=""
# The raw `mergeable` GitHub reported, exported for the same reason as the
# status above: a caller that wants to tell the operator what was OBSERVED
# needs both halves, not one half and an assumption about the other.
CI_MERGE_MERGEABLE=""
# The single `field=value` that actually drove a refusal, e.g.
# "mergeable=CONFLICTING" or "mergeStateStatus=DIRTY". Set only on the two
# branches below that return 1, and cleared otherwise.
#
# It exists so a caller never has to re-derive which field fired. Two fields
# can each refuse, so a message that hardcodes one of them is wrong half the
# time -- and wrong in the specific way this whole Discussion is about: a
# diagnostic asserting something other than what was observed. The caller
# prints this string; it does not reconstruct it.
CI_MERGE_PROBE_TRIGGER=""
# Why the probe could not decide, when CI_MERGE_PROBE is `unknown`. Callers
# that fall through on `unknown` should print this, for the same reason
# CI_CONFLICT_FILES_REASON exists: an unexplained silence reads as an answer.
CI_MERGE_PROBE_REASON=""
# GitHub computes mergeability asynchronously, and the read is what schedules
# the computation -- so the first read of a freshly-pushed branch is routinely
# UNKNOWN. Measured on the code plane (fulcrumaxe/fulcrumaxe) on 2026-09-06: a
# single `gh pr list --json mergeable` over the three open PRs returned
# UNKNOWN for two of them, and one `gh pr view --json mergeable` on each of
# those same two moments later returned MERGEABLE|CLEAN. A merge wrapper
# usually runs shortly after a push, so that first-read UNKNOWN is the common
# case, not the exotic one, and one short bounded retry is the difference
# between this probe answering and not answering when it matters. Bounded by
# construction: at most CI_MERGE_PROBE_ATTEMPTS reads and one fewer sleeps.
CI_MERGE_PROBE_ATTEMPTS="${CI_MERGE_PROBE_ATTEMPTS:-3}"
CI_MERGE_PROBE_INTERVAL="${CI_MERGE_PROBE_INTERVAL:-2}"

_CI_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_CI_REPO_ROOT="$(cd "$_CI_LIB_DIR/../.." && pwd)"
# shellcheck source=scripts/lib/two-repo-mode.sh
# Soft-sourced: a copy of this lib without its sibling keeps today's behaviour.
source "$_CI_LIB_DIR/two-repo-mode.sh" 2>/dev/null || true

# ── Test-seam warning dedupe marker (D#2643, fix round 1) ───────────────────
# See _ci_warn_seam_once, further down, for what this marker guards. Cleared
# HERE, at source time, in the top-level shell — not lazily on first use —
# so a marker a PREVIOUS process left behind (its PID reused by this one)
# can never suppress the warning this process owes. Sourcing happens once
# per process, at the top level, before any subshell exists, which is what
# makes "clear at source time" equivalent to "clear once per process".
#
# Fix round 1 (security review of #272): the clear used to be the whole
# story, and _ci_warn_seam_once treated "mkdir failed but the path already
# exists" as proof that THIS process had already warned. Those are not the
# same fact — a marker this process could not remove (pre-planted in a
# read-only TMPDIR, a symlink, another uid's leftover in a shared sticky
# /tmp, or one that lands in the gap between this rm and the old lazy
# mkdir) satisfied that check without this process ever printing anything.
# The create now happens HERE, right after the clear, in the same top-level
# shell — and whether it succeeded, meaning the directory is genuinely
# ours, is recorded in a plain variable. A plain variable survives into a
# $(...) subshell (the same property the marker file itself needs — see the
# note in _ci_warn_seam_once), so every seam call sees the same answer.
# _ci_warn_seam_once only dedupes when this is "1"; anything else means
# dedupe cannot be trusted, so every call warns instead of guessing. Warn
# more, never less.
CI_STATUS_SEAM_MARKER_DIR="${TMPDIR:-/tmp}/ci-status-seam-warned.$$"
rm -rf "$CI_STATUS_SEAM_MARKER_DIR" 2>/dev/null || true
if mkdir "$CI_STATUS_SEAM_MARKER_DIR" 2>/dev/null; then
  CI_STATUS_SEAM_MARKER_OWNED=1
else
  CI_STATUS_SEAM_MARKER_OWNED=0
fi
# Hardening left undone, on purpose: removing this directory at process
# exit would need an EXIT trap, and this file is sourced by callers that
# set their own (scripts/loop-phased-step5.sh, this suite's own harness) —
# a trap set here would silently replace theirs, not chain with them, which
# is worse than a few leaked empty directories. Each seam-using process
# leaves one behind in ${TMPDIR:-/tmp}; the rm above is what keeps a later
# process with a reused PID from inheriting it.

# ── CI kill switch (D#1944) ────────────────────────────────────────────────
# `ci.yml` gates all three jobs on `vars.CI_DISABLED != 'true'`. A job-level
# `if:` is evaluated BEFORE matrix expansion, so when the switch is on the
# matrix job registers one placeholder check-run named for the unexpanded
# `${{ matrix.workspace }}` expression instead of the three per-leg names this
# gate requires — they can never appear, and the gate blocks every merge.
#
# The fix is for this gate to read the same variable `ci.yml` reads and stand
# down explicitly. Three properties this must hold, in order of how easy they
# are to break:
#
#  1. `disabled` is derived from the repo variable and NOTHING else. It is
#     never inferred from absent or skipped check-runs — "no checks present"
#     with CI enabled stays a hard block (the D#1614 property).
#  2. A read failure is neither "on" nor "off". 404 means the variable is
#     authoritatively absent -> run the gate normally. 403/5xx/network/CLI
#     failure means we do not know -> hard block. The idiom
#         [ "$(gh api ... --jq .value 2>/dev/null)" = "true" ]
#     collapses all three of those into "not disabled", because `gh api` exits
#     non-zero on 404 AND on 403 — which is exactly the hole this closes. So
#     we read the status line with `gh api -i` and branch on the HTTP code.
#     Measured 2026-08-19 on this repo: `-i` prints `HTTP/2.0 200 OK` (rc=0)
#     and `HTTP/2.0 404 Not Found` (rc=1) to stdout in both cases.
#  3. The string comparison matches `ci.yml` byte for byte: exactly `true`,
#     case-sensitive, no trimming. `True`, `1`, `yes`, ` true ` are all "not
#     disabled" in the workflow, so they must be here too.
#
# Echoes exactly one of: disabled | enabled | unknown.
#
# CI_KILL_SWITCH_OVERRIDE is a TEST SEAM ONLY and is honoured solely when
# CI_STATUS_TEST_MODE=1. An env var must never be able to produce a
# stand-down in production — that would make this `--force-no-ci` with a
# nicer name (see tests/test_ci_status_check.sh CS-15).
read -r -d '' _CI_KILL_SWITCH_PY <<'PYEOF' || true
import json, re, sys

raw = sys.stdin.read()
first = raw.split("\n", 1)[0]
m = re.search(r"\b([0-9]{3})\b", first)
status = m.group(1) if m else ""

if status == "404":
    # Authoritatively absent. This is the ONE failure-shaped outcome that is
    # not ambiguous: the variable does not exist, so CI is not disabled.
    print("enabled")
elif status == "200":
    parts = re.split(r"\r?\n\r?\n", raw, maxsplit=1)
    value = None
    if len(parts) == 2:
        try:
            obj = json.loads(parts[1].strip())
            if isinstance(obj, dict):
                value = obj.get("value")
        except Exception:  # noqa: BLE001 — unparseable 200 is "we don't know"
            value = None
    if value is None:
        print("unknown")
    else:
        # Byte-exact, same as `vars.CI_DISABLED != 'true'` in ci.yml.
        print("disabled" if value == "true" else "enabled")
else:
    print("unknown")
PYEOF

# A gh call that hangs would hold the merge gate for good: end it, and the
# caller treats it like any failed read. Without `timeout`, gh runs as before.
_ci_gh() {
  if command -v timeout >/dev/null 2>&1; then
    timeout --kill-after=5s "${CI_GH_TIMEOUT_SECONDS:-20}" gh "$@"
  else
    gh "$@"
  fi
}

_ci_kill_switch_state() {
  local repo="$1"

  if [ "${CI_STATUS_TEST_MODE:-}" = "1" ] && [ -n "${CI_KILL_SWITCH_OVERRIDE+set}" ]; then
    _ci_note_seam_used "CI_KILL_SWITCH_OVERRIDE"
    case "${CI_KILL_SWITCH_OVERRIDE}" in
      HTTP_404)                       printf 'enabled' ;;
      HTTP_403|HTTP_500|GH_API_ERROR) printf 'unknown' ;;
      true)                           printf 'disabled' ;;
      # Any other value stands in for "HTTP 200 with this value" — and only
      # the byte string `true` above yields disabled.
      *)                              printf 'enabled' ;;
    esac
    return 0
  fi

  local raw
  raw="$(_ci_gh api -i "repos/${repo}/actions/variables/CI_DISABLED" 2>&1)" || true
  printf '%s' "$raw" | python3 -c "$_CI_KILL_SWITCH_PY" 2>/dev/null || printf 'unknown'
}

# ── Test-seam master key ─────────────────────────────────────────────────
# CI_STATUS_TEST_MODE=1 arms SIX behaviours, all in this file:
#   1. CI_KILL_SWITCH_OVERRIDE  — kill-switch stand-down mock (_ci_kill_switch_state)
#   2. CI_STATUS_HEAD_SHA_<pr>  — head-SHA mock (_ci_fetch_head_sha)
#   3. CI_STATUS_OVERRIDE_<pr>  — check-runs mock (_ci_fetch_check_runs_json)
#   4. CI_STATUS_TEST_AUDIT_FILE — audit-log redirect (_ci_audit_path)
#   5. CI_PR_FILES_<pr>        — PR file-list mock (check_ci_provenance_gate)
#   6. CI_PROVENANCE_BLOCKED_<disc> — provenance-gate mock (check_ci_provenance_gate)
# One flag is a master key: leaking CI_STATUS_TEST_MODE=1 into a cron or loop
# environment re-arms all six at once, not just the one a caller intended.

# ── Head SHA + check-runs fetch (test-override aware) ───────────────────────
_ci_fetch_head_sha() {
  local pr="$1" repo="$2"
  local mock_var="CI_STATUS_HEAD_SHA_${pr}"
  if [ -n "${!mock_var:-}" ]; then
    if [ "${CI_STATUS_TEST_MODE:-}" = "1" ]; then
      _ci_note_seam_used "_ci_fetch_head_sha"
      printf '%s' "${!mock_var}"
      return 0
    fi
    echo "_ci_fetch_head_sha: ignoring ${mock_var} — set CI_STATUS_TEST_MODE=1 to honour it" >&2
  fi
  _ci_gh pr view "$pr" --repo "$repo" --json headRefOid --jq .headRefOid 2>/dev/null
}

_ci_fetch_check_runs_json() {
  local pr="$1" repo="$2" sha="$3"
  local mock_var="CI_STATUS_OVERRIDE_${pr}"
  if [ -n "${!mock_var:-}" ]; then
    if [ "${CI_STATUS_TEST_MODE:-}" = "1" ]; then
      _ci_note_seam_used "_ci_fetch_check_runs_json"
      local mock_val="${!mock_var}"
      if [ "$mock_val" = "GH_API_ERROR" ]; then
        return 1
      fi
      printf '%s' "$mock_val"
      return 0
    fi
    echo "_ci_fetch_check_runs_json: ignoring ${mock_var} — set CI_STATUS_TEST_MODE=1 to honour it" >&2
  fi
  _ci_gh api "repos/${repo}/commits/${sha}/check-runs" --jq '.check_runs' 2>/dev/null
}

# ── Pure evaluation: check_runs JSON (list) -> STATUS/REASON/FAILING/URL ────
# Structured JSON parsing only — never a bare substring text match on the pass token.
#
# NB: the evaluator script is loaded via `python3 -c` (not `python3 - <<EOF`),
# because a heredoc redirect on `python3 -` consumes stdin as the *program
# text* itself, leaving nothing for the script's own sys.stdin.read() call —
# `-c` keeps stdin free for the piped check-runs JSON.
read -r -d '' _CI_EVAL_PY <<'PYEOF' || true
import json, sys

# The caller parses this output line by line as KEY=VALUE. Check names, run
# URLs and error text come from the API, so a newline inside one must not be
# able to start a new line (e.g. a forged STATUS=pass).
_print = print
def print(*a, **k):  # noqa: A001
    _print(*(str(x).replace("\r", " ").replace("\n", " ") for x in a), **k)

# "left" looks only for red among <required>: absent, running or skipped is the
# merge queue's to judge.
left = sys.argv[1] == "left"
required = sys.argv[2:]

# D#2463: an empty required set is never a legitimate "nothing is required"
# configuration in this codebase — CI_REQUIRED_CHECKS is a single hardcoded,
# heavily-documented bash array (scripts/lib/ci-status-check.sh) and every
# caller passes it verbatim via "${CI_REQUIRED_CHECKS[@]}"; there is no code
# path anywhere that intentionally produces zero names. Reaching this
# evaluator with zero required names therefore means the caller's array
# failed to populate — a bug, not a policy choice — and the four-bucket
# state machine below has no bucket for "nothing to check" other than the
# vacuously-true `else: STATUS=pass` at the bottom, which would silently
# wave through a real PR because of a caller-side defect. Refuse loudly
# before reaching that branch instead of ever letting an empty list arrive
# there.
if not required:
    print("STATUS=fail")
    print("REASON=required-checks list is empty — refusing to treat an empty set as 'nothing required'; this means the caller's required-checks configuration failed to populate")
    print("FAILING=")
    print("URL=")
    sys.exit(0)

try:
    raw = sys.stdin.read()
    if left:  # --paginate gives a stream of runs, not one list
        runs, dec, i = [], json.JSONDecoder(), 0
        while raw[i:].strip():
            i = len(raw) - len(raw[i:].lstrip())
            run, i = dec.raw_decode(raw, i)
            runs.append(run)
    else:
        runs = json.loads(raw) if raw.strip() else []
    if not isinstance(runs, list):
        runs = runs.get("check_runs", []) if isinstance(runs, dict) else []
except Exception as e:  # noqa: BLE001 — malformed/garbled response is a hard block
    print("STATUS=fail")
    print(f"REASON=malformed check-runs response: {e}")
    print("FAILING=")
    print("URL=")
    sys.exit(0)

# Trust filter: only check-runs posted by the real github-actions App are
# honored. A fork can install a third-party App and post a spoofed "success"
# check-run under a required name — this filter rejects it (D#1614 AC-5).
trusted = [
    r for r in runs
    if isinstance(r, dict) and (left or (r.get("app") or {}).get("slug") == "github-actions")
]

if not trusted and not left:
    # Fail-closed (AC-6/AC-7): zero registered check-runs is "pending", NEVER "pass".
    print("STATUS=pending")
    print("REASON=no github-actions check-runs registered yet for this head")
    print("FAILING=")
    print("URL=")
    sys.exit(0)

# D#2463: group ALL check-runs sharing a required name, not just the last one
# seen. A real rollup (fulcrumaxe/fulcrumaxe PR #155, measured on head
# 4933635) had three required names — "PR link policy", "PR mutation
# evidence", "publish denylist" — each posted twice (two separate workflow
# runs on the same head SHA), and the GitHub API does not return check-runs
# in chronological order: on that PR the OLDER of each duplicated pair came
# LAST in the array, not the newer one. The previous `by_name[name] = r`
# picked whichever entry happened to be last in API response order and
# called that "last occurrence wins (reruns appear later)" — an assumption
# the real data contradicts. Picking by array position instead of by outcome
# is exactly the shape of bug that lets a stale success silently overwrite a
# live failure, or vice versa, depending on response ordering neither this
# script nor GitHub's docs guarantee.
by_name = {}
for r in trusted:
    name = r.get("name")
    if name in required:
        by_name.setdefault(name, []).append(r)

# Four buckets, not three. `skipped` was in the accept set beside `success`
# until D#1987 — a required check that never ran read as a required check that
# passed. `success` is now the only conclusion that clears a required name, and
# `skipped` gets a bucket of its own rather than being folded into `failing`,
# because "the check went red" and "the check did not run" are different
# operator actions and want different first moves.
def _bucket(r):
    if r.get("status") != "completed":
        return "pending"
    conclusion = r.get("conclusion")
    if conclusion == "success":
        return "success"
    if conclusion == "skipped":
        return "did_not_run"
    # cancelled / timed_out / neutral / stale / action_required / failure
    # and anything GitHub adds later: unknown conclusions fail closed.
    return "failing"

# Fail-closed ordering for combining duplicates of the SAME required name:
# a real failure outranks a no-run, which outranks still-pending, which
# outranks success. A name is only clear (`success`) when EVERY SURVIVING
# candidate for it (see _surviving_candidates below) is a completed success
# — one bad candidate is enough to hold the name back. Two independent runs
# tied at the same rank, or both unrankable, are exactly the case this
# evaluator has no reliable way to order (see the comment above `by_name`),
# and on a merge gate that has to fail closed against contributors we've
# never met, refusing to merge on an unresolved duplicate is the safe
# direction to be wrong in.
_BUCKET_RANK = {"failing": 0, "did_not_run": 1, "pending": 2, "success": 3}

# D#2548: narrow duplicates of the SAME required name to the surviving
# lineage(s) before the worst-wins tie-break above ever runs.
#
# GitHub's own re-run button already collapses same-lineage attempts to one
# entry server-side — an attempt-2 check-run REPLACES its attempt-1
# predecessor in this list rather than appearing alongside it (verified
# directly against a live re-run on fulcrumaxe/fulcrumaxe PR #182, workflow
# run 34601379411). So every duplicate this evaluator ever sees is already a
# genuinely independent check_suite/workflow run, not an attempt pair — a
# rule keyed on run_attempt would be a no-op on the real defect.
#
# The real defect: pr-gates.yml triggers on `edited` as well as `synchronize`
# specifically so PR-body-reading checks like "PR mutation evidence" get a
# fresh, independent run when the body changes with no new head commit. Two
# runs of the same required name can legitimately disagree at ONE head SHA —
# one evaluated a stale body, the other a corrected one — and the newer run
# should supersede the older, the same way a re-run supersedes an attempt.
#
# Signal used: check_suite.id, falling back to the check-run's own `id` when
# check_suite is absent. Both are integer resource ids GitHub's backend
# assigns at CREATION time, before any of the run's own job steps execute —
# nothing in a fork's workflow content can move, inflate, or race this value;
# a fork controls how long its job takes to run (started_at / completed_at),
# never the id it is handed when the run is queued. Verified directly on PR
# #182: three independent runs of "PR mutation evidence" at one head SHA had
# check_suite ids 93732211550 (queued ~12:57), 93735350021 (queued ~13:09),
# and 93731517752 for a manual re-run of the original 12:54 lineage — the
# re-run's id correctly sorts BEFORE the other two, because re-running an old
# lineage doesn't create a new one; it is still that lineage's stale, frozen
# event payload. D#2463's "no reliable ordering signal" concern was about
# array POSITION and wall-clock timestamps, both of which a job's own steps
# can influence (e.g. a slow step inflates completed_at); a creation-time id
# is neither.
#
# An entry with no check_suite and no id — every synthetic fixture in this
# suite, and the only shape D#2463's own CS-22 tests construct — can't be
# ranked at all, so it is never treated as superseded: it stays a candidate
# for worst-wins alongside whatever the newest RANKED entry is. When nothing
# in a name's duplicate set carries a rank, every entry is a candidate and
# the result is byte-for-byte the D#2463 behaviour — worst-wins over the
# whole set. CS-22a-d exercise exactly that path, unchanged.
#
# `kind` distinguishes which of the two integer sequences a rank came from.
# check_suite.id and a bare check-run id are independent GitHub id spaces —
# comparing a value from one against a value from the other has no meaning,
# the same way comparing a PR number to a commit's tree-object count would
# not. Not reachable through the `/commits/{sha}/check-runs` endpoint this
# lib fetches from (GitHub Actions always posts check_suite on its own
# check-runs, so a real duplicate set for one required name is always
# entirely one kind or the other), so this is fixture-only today — but
# `_surviving_candidates` below refuses to rank across a mixed set rather
# than leaving the cross-sequence comparison undocumented and silently
# "working" by accident of tuple ordering.
def _lineage_rank(r):
    cs = r.get("check_suite")
    if isinstance(cs, dict) and isinstance(cs.get("id"), int):
        return ("check_suite", cs["id"])
    rid = r.get("id")
    if isinstance(rid, int):
        return ("check_run", rid)
    return None

# D#2551: the only independent (non-id) signal this endpoint's check-run
# objects carry is `started_at`. It is NOT trustworthy as a ranking signal
# itself — D#2548's own comment above notes a fork's job steps can inflate
# started_at/completed_at — but that is exactly why it is safe to use here
# only as a monotonicity GUARD: the guard's one action on firing is to fall
# back to D#2463 worst-status-wins, which is already the safe baseline, so a
# fork nudging its own started_at can only ever trigger a spurious-but-safe
# fallback, never a MORE permissive outcome than worst-wins.
def _lineage_started_at(r):
    v = r.get("started_at")
    return v if isinstance(v, str) and v else None

def _surviving_candidates(entries, name):
    ranked = [(r, _lineage_rank(r)) for r in entries]
    known = [(r, rank) for r, rank in ranked if rank is not None]
    if not known:
        return list(entries)

    kinds = {rank[0] for _, rank in known}
    if len(kinds) > 1:
        print(
            f"WARNING: required check {name!r} has duplicate entries ranked "
            f"by two different id sequences (check_suite.id and check-run "
            f"id) — these are not comparable; falling back to "
            f"worst-status-wins for {name!r} only",
            file=sys.stderr,
        )
        return list(entries)

    max_rank = max(rank[1] for _, rank in known)
    candidates = [r for r, rank in known if rank[1] == max_rank]

    # The ranking above assumes a later-created check_suite (or check-run)
    # always gets a higher id. GitHub does not document that as a guarantee
    # — it is an invariant PR #185 observed, not one it can enforce. Cross
    # check it here: when every entry in this name's duplicate set carries a
    # `started_at`, the id-highest entry must also be the chronologically
    # newest one. If it is not, the assumption has broken for this check
    # name right now, and trusting the id ranking any further would let a
    # stale green suite silently outrank a live red one — the one fail-open
    # direction D#2463's plain worst-wins never had. Fall back to it, per
    # name, rather than propagate a ranking that can no longer be justified.
    known_times = [(r, _lineage_started_at(r)) for r, _ in known]
    if len(known_times) > 1 and all(t is not None for _, t in known_times):
        newest_by_time = max(known_times, key=lambda rt: rt[1])[0]
        if not any(newest_by_time is c for c in candidates):
            print(
                f"WARNING: required check {name!r} — check_suite.id ranking "
                f"broke: the id-highest duplicate is not the chronologically "
                f"newest one (by started_at). Falling back to "
                f"worst-status-wins for {name!r} only.",
                file=sys.stderr,
            )
            return list(entries)

    candidates += [r for r, rank in ranked if rank is None]
    return candidates

# The generated pipeline's job is skipped by its own `if:` on a title or body
# edit. That run is newer but says nothing about the head, so it must not
# replace an earlier real result for the same head (kept in step with
# CI_GENERATED_CHECK above). A name whose only runs were skipped still reads as
# "did not run".
_GENERATED_CHECK = "fulcrumaxe-ci / test"

if left:
    groups = {}
    for name, entries in by_name.items():
        for r in entries:
            groups.setdefault((name, (r.get("app") or {}).get("slug")), []).append(r)
    red = sorted({name for (name, _), entries in groups.items()
                  if _bucket(min(_surviving_candidates(entries, name), key=lambda r: _BUCKET_RANK[_bucket(r)]))
                  in ("failing", "did_not_run")})
    print("STATUS=" + ("fail" if red else "pass"))
    print("FAILING=" + ",".join(red))
    sys.exit(0)

missing, pending, failing, did_not_run = [], [], [], []
# Whether every pending check is still `queued` (nothing has picked it up).
# It only feeds a message in the wait loop, never STATUS.
queued_only = True
for name in required:
    entries = by_name.get(name)
    if entries and name == _GENERATED_CHECK:
        real = [r for r in entries if _bucket(r) != "did_not_run"]
        if real:
            entries = real
    if not entries:
        missing.append(name)
        continue
    worst = min(_surviving_candidates(entries, name), key=lambda r: _BUCKET_RANK[_bucket(r)])
    bucket = _bucket(worst)
    if bucket == "success":
        continue
    elif bucket == "pending":
        pending.append(name)
        queued_only = queued_only and worst.get("status") == "queued"
    elif bucket == "did_not_run":
        did_not_run.append((name, worst.get("html_url") or ""))
    else:
        failing.append((name, worst.get("html_url") or ""))

# Report order: absent, then red, then did-not-run, then pending. A red check
# outranks a skipped one on a mixed set because it is the more concrete signal,
# so STATUS and the head of REASON are red-first.
#
# But outranking is not the same as replacing. On a mixed red+skipped set the
# skipped names are carried explicitly into both operator-visible fields — a
# trailing "; also did not run: ..." clause on REASON, and their own entries in
# FAILING. Dropping them here would collapse two distinct causes into one
# report, which is the exact defect this evaluator was changed to remove; doing
# it inside the fix would have been worse than not fixing it, because the
# remaining single cause looks complete.
if missing:
    print("STATUS=fail")
    print("REASON=required check absent: " + ", ".join(missing))
    print("FAILING=" + ",".join(missing))
    print("URL=")
elif failing:
    failed_names = [n for n, _ in failing]
    also_skipped = [n for n, _ in did_not_run]
    url = next((u for _, u in failing if u), "")
    reason = "required check(s) failed: " + ",".join(failed_names)
    if also_skipped:
        reason += "; also did not run: " + ",".join(also_skipped)
    print("STATUS=fail")
    print("REASON=" + reason)
    print("FAILING=" + ",".join(failed_names + also_skipped))
    print("URL=" + url)
elif did_not_run:
    names = ",".join(n for n, _ in did_not_run)
    url = next((u for _, u in did_not_run if u), "")
    print("STATUS=skipped")
    print("REASON=required check(s) did not run: " + names)
    print("FAILING=" + names)
    print("URL=" + url)
elif pending:
    print("STATUS=pending")
    print("REASON=required check(s) still pending: " + ",".join(pending))
    print("FAILING=")
    print("URL=")
    print("QUEUED_ONLY=" + ("1" if queued_only else "0"))
else:
    print("STATUS=pass")
    print("REASON=")
    print("FAILING=")
    print("URL=")
PYEOF

_ci_evaluate() {
  python3 -c "$_CI_EVAL_PY" required "$@"
}

# ── Public: check_ci_status <pr> <repo> [--wait] ────────────────────────────
# A caller that merges sets CI_STATUS_PIN to the one commit it is judging, and
# that commit's checks are read however the branch moves meanwhile. Assigned
# here so that nothing from the environment stands in for it.
CI_STATUS_PIN=""
check_ci_status() {
  local pr="$1" repo="$2" wait_mode="${3:-}"
  CI_STATUS_FAIL_REASON=""
  CI_STATUS_FAILING_CHECKS=""
  CI_STATUS_RUN_URL=""
  CI_STATUS_HEAD_SHA=""
  CI_STATUS_STATE=""

  # Kill-switch read comes FIRST — before the head SHA and check-run fetches.
  # When CI is off there are no check-runs to spend an API call on, and no
  # amount of waiting will make them appear.
  local kill_switch
  kill_switch="$(_ci_kill_switch_state "$repo")"
  case "$kill_switch" in
    disabled)
      CI_STATUS_STATE="disabled"
      CI_STATUS_FAIL_REASON=""
      return 2
      ;;
    unknown)
      CI_STATUS_STATE="fail"
      CI_STATUS_FAIL_REASON="could not determine CI_DISABLED state (repo variable read failed with a non-404 status) — failing closed"
      return 1
      ;;
  esac

  # Bounded by construction — a fixed max iteration count, not an open-ended retry.
  local max_iters=1
  if [ "$wait_mode" = "--wait" ]; then
    max_iters=$(( (CI_MAX_WAIT_SECONDS / CI_POLL_INTERVAL) + 1 ))
    [ "$max_iters" -lt 1 ] && max_iters=1
  fi

  # The iteration the current queued-only streak began on; empty when none.
  local queued_since="" queued_warned=0

  local i
  for (( i = 1; i <= max_iters; i++ )); do
    local sha="${CI_STATUS_PIN:-}"
    # `|| sha=""`: under `set -e` a failed read must reach the refusal below.
    [ -n "$sha" ] || sha="$(_ci_fetch_head_sha "$pr" "$repo")" || sha=""
    if [ -z "$sha" ]; then
      CI_STATUS_STATE="fail"
      CI_STATUS_FAIL_REASON="could not resolve head SHA for PR #$pr (gh pr view failed)"
      return 1
    fi
    CI_STATUS_HEAD_SHA="$sha"

    local raw rc=0
    raw="$(_ci_fetch_check_runs_json "$pr" "$repo" "$sha")" || rc=$?
    if [ "$rc" -ne 0 ]; then
      CI_STATUS_STATE="fail"
      CI_STATUS_FAIL_REASON="gh api call for check-runs failed (pr=$pr sha=$sha) — failing closed"
      return 1
    fi

    local rrc=0
    _ci_resolve_required "$pr" "$repo" "$raw" "$sha" || rrc=$?
    if [ "$rrc" -eq 1 ]; then
      CI_STATUS_STATE="fail"
      return 1
    elif [ "$rrc" -eq 4 ]; then
      CI_STATUS_STATE="pending"
      [ -n "$CI_STATUS_FAIL_REASON" ] || CI_STATUS_FAIL_REASON="repo has active workflows but no check-runs are registered yet for this head"
      if [ "$wait_mode" = "--wait" ] && [ "$i" -lt "$max_iters" ]; then
        sleep "$CI_POLL_INTERVAL"
        continue
      fi
      [ "$wait_mode" = "--wait" ] && CI_STATUS_FAIL_REASON="CI wait timed out after ${CI_MAX_WAIT_SECONDS}s — ${CI_STATUS_FAIL_REASON}"
      return 1
    fi
    if [ "$CI_REQUIRED_SOURCE" = "none" ]; then
      CI_STATUS_STATE="no_ci"
      echo "[ci-status] NO CI CONFIGURED for ${repo}: no active workflows, no required checks (PR #$pr, sha=$sha)." >&2
      if _ci_allow_no_ci; then
        CI_STATUS_FAIL_REASON=""
        echo "[ci-status] ci.allow_no_ci is true — this merge proceeds with no CI signal." >&2
        return 3
      fi
      CI_STATUS_FAIL_REASON="no CI configured on ${repo} (no workflows, no required checks) and ci.allow_no_ci is false. To merge anyway, set {\"ci\": {\"allow_no_ci\": true}} in .autonomous-team/config.json, or add a workflow."
      return 1
    fi

    local result status="" reason="" failing="" url="" queued_only="0"
    # An evaluator that dies leaves status empty, which the `*)` arm refuses.
    result="$(printf '%s' "$raw" | _ci_evaluate "${CI_REQUIRED_SET[@]}")" || result=""
    while IFS='=' read -r k v; do
      case "$k" in
        STATUS)      status="$v" ;;
        REASON)      reason="$v" ;;
        FAILING)     failing="$v" ;;
        URL)         url="$v" ;;
        QUEUED_ONLY) queued_only="$v" ;;
      esac
    done <<< "$result"

    case "$status" in
      pass)
        if ! _ci_check_left_to_queue "$repo" "$sha"; then
          CI_STATUS_STATE="fail"
          return 1
        fi
        CI_STATUS_STATE="pass"
        # D#2271 PR-a: the positive-signal marker. Written here, once, on
        # the single branch that means the required checks were actually
        # read and found green — see the CI_GATE_VERIFIED_KIND comment
        # near the top of this file for why this is the only place it
        # needs to be written.
        local left_note=""
        [ "${#CI_LEFT_TO_QUEUE[@]}" -eq 0 ] || left_note="$(printf ', %s' "${CI_LEFT_TO_QUEUE[@]}")"
        ci_write_audit "$CI_GATE_VERIFIED_KIND" "$pr" "$sha" "" "" "required checks green${left_note:+; left to the queue: ${left_note#, }}"
        return 0
        ;;
      fail)
        CI_STATUS_STATE="fail"
        CI_STATUS_FAIL_REASON="$reason"
        CI_STATUS_FAILING_CHECKS="$failing"
        CI_STATUS_RUN_URL="$url"
        return 1
        ;;
      skipped)
        # SEC-2 (D#1987). Reaching this branch already proves the kill switch
        # is OFF: the CI_DISABLED read happens at the top of this function and
        # returns 2 before any check-run is fetched, so `disabled` and
        # `skipped` can never be confused for one another. With the switch off,
        # a required check reporting `skipped` has no legitimate explanation
        # left — the job registered, so it was not path-filtered away (that
        # yields an ABSENT check-run, handled above), and nothing turned CI
        # off. What remains is a workflow edit that added a false job-level
        # `if:`, which is exactly the self-suppression this state exists to
        # catch.
        #
        # Exit code stays 1 on purpose. Every caller already treats "not 0 and
        # not 2" as a block, so a new code would buy nothing and would risk a
        # caller that enumerates codes letting this through. The distinction
        # lives in CI_STATUS_STATE and CI_STATUS_FAIL_REASON, which is where a
        # human reading the block needs it.
        CI_STATUS_STATE="skipped"
        CI_STATUS_FAIL_REASON="$reason"
        CI_STATUS_FAILING_CHECKS="$failing"
        CI_STATUS_RUN_URL="$url"
        return 1
        ;;
      pending)
        CI_STATUS_STATE="pending"
        if [ "$queued_only" = "1" ]; then
          [ -n "$queued_since" ] || queued_since="$i"
          if [ "$queued_warned" -eq 0 ] && [ $(( (i - queued_since) * CI_POLL_INTERVAL )) -ge "$CI_QUEUED_WARN_SECONDS" ]; then
            echo "[ci-status] no runner is picking up jobs — every pending check is still queued; check the repository's runners" >&2
            queued_warned=1
          fi
        else
          queued_since=""
        fi
        if [ "$wait_mode" = "--wait" ] && [ "$i" -lt "$max_iters" ]; then
          CI_STATUS_FAIL_REASON="$reason"
          sleep "$CI_POLL_INTERVAL"
          continue
        fi
        if [ "$wait_mode" = "--wait" ]; then
          CI_STATUS_FAIL_REASON="CI wait timed out after ${CI_MAX_WAIT_SECONDS}s — $reason"
          if [ "$queued_warned" -eq 1 ] && [ "$queued_only" = "1" ]; then
            CI_STATUS_FAIL_REASON="$CI_STATUS_FAIL_REASON — no runner picked up the job"
          fi
        else
          CI_STATUS_FAIL_REASON="$reason"
        fi
        return 1
        ;;
      *)
        CI_STATUS_STATE="fail"
        CI_STATUS_FAIL_REASON="unrecognized CI status evaluator response"
        return 1
        ;;
    esac
  done

  CI_STATUS_STATE="pending"
  CI_STATUS_FAIL_REASON="CI wait timed out after ${CI_MAX_WAIT_SECONDS}s — checks still pending"
  return 1
}

# ── Public: check_ci_provenance_gate <pr> <repo> <discussion> ───────────────
# Provenance ordering (AC-15): sits AFTER the D#1588 provenance:external /
# intake-approved human gate. Delegates the classification to
# external_intake_gate.py rather than re-deriving it.
check_ci_provenance_gate() {
  local pr="$1" repo="$2" disc="$3"
  CI_STATUS_FAIL_REASON=""

  local touches_workflows="false"
  local files_mock="CI_PR_FILES_${pr}"
  local files_list
  if [ -n "${!files_mock:-}" ] && [ "${CI_STATUS_TEST_MODE:-}" = "1" ]; then
    _ci_note_seam_used "CI_PR_FILES"
    files_list="${!files_mock}"
  else
    if [ -n "${!files_mock:-}" ]; then
      echo "check_ci_provenance_gate: ignoring ${files_mock} — set CI_STATUS_TEST_MODE=1 to honour it" >&2
    fi
    # D#2630 fix round 2: this used to be two separate `gh pr view` calls,
    # and the "how many paths did we get back" side of the comparison was a
    # LINE count (`grep -c '.'` over `--jq '.files[].path'` output), not a
    # file count. A path containing a literal newline prints across two
    # lines, so one such path inflates that count by one — enough for a
    # >100-file PR's truncated 100-entry response to line up with its own
    # `changedFiles` total and pass. Fetch both fields in ONE call and
    # compute both numbers from that single JSON response with jq's
    # `.files | length` — an array count, which a newline inside one path's
    # string value can never inflate — instead of a text-line count.
    local pr_json
    pr_json="$(gh pr view "$pr" --repo "$repo" --json files,changedFiles 2>/dev/null)"
    local pr_json_rc=$?
    if [ "$pr_json_rc" -ne 0 ]; then
      CI_STATUS_FAIL_REASON="could not read the file list for PR #$pr (gh pr view --json files,changedFiles failed, rc=$pr_json_rc) — cannot tell whether it modifies .github/workflows/**, failing closed"
      return 1
    fi

    local changed_files_count returned_files_count
    changed_files_count="$(printf '%s' "$pr_json" | jq -r '.changedFiles' 2>/dev/null)"
    returned_files_count="$(printf '%s' "$pr_json" | jq -r '(.files | length)' 2>/dev/null)"
    if ! [[ "$changed_files_count" =~ ^[0-9]+$ ]] || ! [[ "$returned_files_count" =~ ^[0-9]+$ ]]; then
      CI_STATUS_FAIL_REASON="could not read changedFiles/files for PR #$pr (gh pr view --json files,changedFiles returned a non-numeric changedFiles or files count) — cannot verify the file list is complete, failing closed"
      return 1
    fi

    # changedFiles=0 alongside a non-empty files array isn't a cap/truncation
    # shape at all — it's gh handing back an internally inconsistent
    # response. Neither number can be trusted over the other here, so this
    # fails closed with its own reason rather than falling into the generic
    # mismatch message below.
    if [ "$changed_files_count" -eq 0 ] && [ "$returned_files_count" -gt 0 ]; then
      CI_STATUS_FAIL_REASON="PR #$pr reports changedFiles=0 but gh pr view --json files returned $returned_files_count path(s) — an inconsistent response from gh, failing closed"
      return 1
    fi

    # Fail closed on ANY mismatch, not just a shortfall (-lt): a returned
    # count larger than changedFiles is exactly as unverifiable as a smaller
    # one — an exact match is what "the file list is complete" requires.
    if [ "$returned_files_count" -ne "$changed_files_count" ]; then
      CI_STATUS_FAIL_REASON="PR #$pr reports $changed_files_count changed files but gh pr view --json files returned $returned_files_count (gh pr view never paginates past 100) — cannot tell whether a truncated or inflated list is accurate, failing closed"
      return 1
    fi

    files_list="$(printf '%s' "$pr_json" | jq -r '.files[].path' 2>/dev/null)"
  fi
  if printf '%s\n' "$files_list" | grep -q '^\.github/workflows/'; then
    touches_workflows="true"
  fi

  if [ "$touches_workflows" != "true" ]; then
    return 0
  fi

  # SEC-3 (D#1987). While the kill switch is ON, no check-run exists for this
  # head, so nothing can contradict a workflow edit: the gate has already stood
  # down (rc=2) and is merging on trust. A PR that rewrites `.github/workflows/**`
  # in that window is editing the very thing that will decide the next PR's fate,
  # with the only instrument that could have caught it switched off. So it is
  # blocked here regardless of provenance — the provenance check below only ever
  # covered `provenance:external` PRs, which left every internal agent PR
  # touching a workflow unexamined, and an internal agent "fixing CI" by turning
  # a job off is the realistic actor in this model, not an outside attacker.
  #
  # This is scoped, not a blanket refusal, in two directions: it fires only for
  # PRs that touch a workflow file (a PR touching none returned 0 above), and it
  # SELF-REMOVES the moment CI_DISABLED goes back to something other than the
  # byte string `true`. It is not a standing restriction on editing workflows —
  # it is a restriction on editing them while the referee is off the field. Turn
  # CI back on with scripts/set-ci-kill-switch.sh and the PR proceeds.
  if [ "$(_ci_kill_switch_state "$repo")" = "disabled" ]; then
    CI_STATUS_FAIL_REASON="CI_DISABLED='true' and this PR modifies .github/workflows/** — no check-run can exist to verify the edit, so the change is blocked until CI is switched back on (D#1987 SEC-3; applies regardless of provenance)"
    return 1
  fi

  local gate_mock="CI_PROVENANCE_BLOCKED_${disc}"
  if [ -n "${!gate_mock:-}" ] && [ "${CI_STATUS_TEST_MODE:-}" = "1" ]; then
    _ci_note_seam_used "CI_PROVENANCE_BLOCKED"
    if [ "${!gate_mock}" = "yes" ]; then
      CI_STATUS_FAIL_REASON="provenance:external PR modifies .github/workflows/** — CI result not honored until the D#1588 intake-approved gate clears (D#$disc)"
      return 1
    fi
    return 0
  fi
  if [ -n "${!gate_mock:-}" ]; then
    echo "check_ci_provenance_gate: ignoring ${gate_mock} — set CI_STATUS_TEST_MODE=1 to honour it" >&2
  fi

  if ! python3 "$_CI_LIB_DIR/external_intake_gate.py" check-discussion "$disc" >/dev/null 2>&1; then
    CI_STATUS_FAIL_REASON="provenance:external PR modifies .github/workflows/** — CI result not honored until the D#1588 intake-approved gate clears (D#$disc)"
    return 1
  fi
  return 0
}

# ── Public: ci_merge_sha_pinned <pr> <repo> <sha> ───────────────────────────
# TOCTOU fix (AC-8): SHA-pin the merge call itself via `gh pr merge
# --match-head-commit`. GitHub's merge API returns 409 (surfaced by gh as a
# non-zero exit + "Head branch was modified" message) if the head moved since
# <sha> was evaluated. Re-checking status before calling merge is NOT
# sufficient on its own — the pin on the merge call closes the race.
ci_merge_sha_pinned() {
  local pr="$1" repo="$2" sha="$3"
  # D#2020: optional 4th arg selects whether --delete-branch is passed.
  # Default "delete" is today's pre-D#2020 behaviour, so any caller that
  # doesn't know about branch dependents (there is currently none) still
  # gets the old three-arg semantics. Pass "keep" when the caller has
  # determined (via pr-dependents.sh) that an open PR is based on this
  # branch.
  local delete_branch_mode="${4:-delete}"
  local -a _merge_flags=(--squash --match-head-commit "$sha")
  # Two-repo mode: the code repo's own auto-delete removes merged branches.
  if [ "$delete_branch_mode" != "keep" ] \
     && ! { declare -F two_repo_mode_active >/dev/null 2>&1 && two_repo_mode_active; }; then
    _merge_flags+=(--delete-branch)
  fi

  if [ "${CI_MERGE_MODE:-}" = "echo" ]; then
    echo "CI_MERGE_ARGS: pr=$pr repo=$repo sha=$sha ${_merge_flags[*]}"
    return 0
  fi
  if [ "${CI_MERGE_MODE:-}" = "conflict" ]; then
    CI_STATUS_FAIL_KIND="head-moved"
    CI_STATUS_FAIL_REASON="merge aborted: head moved since CI check (simulated 409, sha=$sha)"
    return 9
  fi

  local out rc=0
  CI_STATUS_FAIL_KIND=""
  out=$(gh pr merge "${_merge_flags[@]}" "$pr" --repo "$repo" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    if printf '%s' "$out" | grep -qiE 'head branch was modified|does not match|match-head-commit'; then
      CI_STATUS_FAIL_KIND="head-moved"
      CI_STATUS_FAIL_REASON="merge aborted: head moved since CI check (sha=$sha no longer current)"
      return 9
    fi
    # Classify so the caller can print a cause-specific remedy. Order matters:
    # a conflict payload and a permissions payload are both "HTTP 4xx" to gh.
    if printf '%s' "$out" | grep -qiE 'not mergeable|merge conflict|conflicting|conflicts with|cannot be merged|is dirty'; then
      CI_STATUS_FAIL_KIND="conflict"
    elif printf '%s' "$out" | grep -qiE 'permission|forbidden|not authorized|resource not accessible|HTTP 40[13]'; then
      CI_STATUS_FAIL_KIND="permissions"
    elif printf '%s' "$out" | grep -qiE 'HTTP [0-9]{3}|graphql|rate limit|could not resolve|connection refused|timeout'; then
      CI_STATUS_FAIL_KIND="api"
    else
      CI_STATUS_FAIL_KIND="unknown"
    fi
    CI_STATUS_FAIL_REASON="merge command failed: $out"
    return 1
  fi
  # Surface gh's own confirmation output (Visibility over silence) — this was
  # captured above only for error-pattern classification, not to swallow it.
  [ -n "$out" ] && printf '%s\n' "$out"
  return 0
}

# ── Public: ci_conflicting_files <base_ref> <head_ref> ──────────────────────
# Best-effort: names the paths that actually conflict between two refs, by
# asking the LOCAL object store via `git merge-tree --write-tree` (git >= 2.40,
# which is when --name-only landed; --write-tree itself dates to 2.38).
#
# GitHub's merge API does not enumerate conflicting paths, and `gh pr view
# --json files` lists the PR's *changed* files, not its conflicting ones -- so
# there is no way to get this from data the wrapper already holds. It has to be
# computed locally, which means it can legitimately be unavailable (refs not
# fetched, not in a repo, old git).
#
# Contract: this function NEVER fails the caller (always returns 0) and NEVER
# guesses. On success CI_CONFLICT_FILES holds one path per line. Otherwise it
# is empty and CI_CONFLICT_FILES_REASON explains why -- callers must print that
# reason. Silently omitting the list, or printing a fabricated one, is a bug.
ci_conflicting_files() {
  local base="$1" head="$2"
  # Resolve refs against the PROJECT repo, not whatever directory the operator
  # happened to run the wrapper from. Third arg is a test seam.
  local repo_dir="${3:-${CI_CONFLICT_REPO_DIR:-$_CI_REPO_ROOT}}"
  CI_CONFLICT_FILES=""
  CI_CONFLICT_FILES_REASON=""

  if ! command -v git >/dev/null 2>&1; then
    CI_CONFLICT_FILES_REASON="git not available on PATH"
    return 0
  fi
  if ! git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1; then
    CI_CONFLICT_FILES_REASON="$repo_dir is not a git repository"
    return 0
  fi

  local base_sha head_sha
  base_sha=$(git -C "$repo_dir" rev-parse --verify --quiet "${base}^{commit}" 2>/dev/null || true)
  if [ -z "$base_sha" ]; then
    base_sha=$(git -C "$repo_dir" rev-parse --verify --quiet "origin/${base}^{commit}" 2>/dev/null || true)
  fi
  if [ -z "$base_sha" ]; then
    CI_CONFLICT_FILES_REASON="base ref '${base}' not fetched locally"
    return 0
  fi
  head_sha=$(git -C "$repo_dir" rev-parse --verify --quiet "${head}^{commit}" 2>/dev/null || true)
  if [ -z "$head_sha" ]; then
    CI_CONFLICT_FILES_REASON="head ref '${head}' not fetched locally"
    return 0
  fi

  local out rc=0
  out=$(git -C "$repo_dir" merge-tree --write-tree --name-only "$base_sha" "$head_sha" 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    CI_CONFLICT_FILES_REASON="local merge-tree of ${base} and ${head} reports no conflict (local refs may be stale)"
    return 0
  fi
  if [ "$rc" -ne 1 ]; then
    CI_CONFLICT_FILES_REASON="git merge-tree --write-tree --name-only unavailable or failed (rc=$rc; needs git >= 2.40)"
    return 0
  fi

  # Output shape: <tree oid> NL <conflicted paths...> NL blank NL <messages>.
  local files
  files=$(printf '%s\n' "$out" | tail -n +2 | sed -e '/^$/q' | sed -e '/^$/d')
  if [ -z "$files" ]; then
    CI_CONFLICT_FILES_REASON="git merge-tree reported a conflict but named no paths"
    return 0
  fi
  CI_CONFLICT_FILES="$files"
  return 0
}

# ── Public: ci_probe_mergeable <pr> <repo> ──────────────────────────────────
# Answers one question cheaply -- "does GitHub already know this branch cannot
# merge?" -- so a caller can refuse before spending CI_MAX_WAIT_SECONDS on a
# wait that can never succeed.
#
# Why it has to come first (D#2339): a CONFLICTING PR gets zero check-runs from
# GitHub, so the CI wait on one always runs to its full 1200-second timeout and
# then reports "CI wait timed out ... no github-actions check-runs registered
# yet for this head". That is a misdiagnosis -- the branch conflicts and could
# never have produced a check-run -- and it is a twenty-minute one.
#
# Returns 1 ONLY for a state that certainly cannot merge, and 0 for everything
# else including its own failures. That fail-open is deliberate: this probe
# only ever ACCELERATES a refusal the merge itself already produces (GitHub
# answers HTTP 405 on a conflicting merge, which ci_merge_sha_pinned classifies
# as `conflict`), so a probe that refused on a transient API blip would add a
# brand-new way to fail where there was previously only a slow one.
#
# The states are not interchangeable, so each gets an explicit decision:
#   mergeable=CONFLICTING    -> refuse. GitHub's own answer, unambiguous.
#   mergeStateStatus=DIRTY   -> refuse. The status that means "the merge commit
#                               cannot be cleanly created". Consulted only when
#                               `mergeable` did not already say MERGEABLE, so
#                               it can never contradict the authoritative field.
#   mergeStateStatus=BLOCKED -> do NOT refuse. It means a required review or
#                               check is missing, which this script's own label
#                               and CI-status gates already refuse on, by name.
#                               Refusing twice for one reason is worse than
#                               once, and their message is the specific one.
#   mergeStateStatus=BEHIND  -> do NOT refuse. Behind is still mergeable; a
#                               squash merge of a behind-but-clean branch
#                               succeeds, so refusing would block good merges.
#   UNKNOWN / anything else  -> do NOT refuse. "Not computed yet" is not a
#                               conflict, and treating it as one would make a
#                               freshly-pushed branch unmergeable for exactly
#                               the wrong reason -- the same class of
#                               misdiagnosis this probe exists to end.
#
# Two of those rows refuse, so callers MUST print CI_MERGE_PROBE_TRIGGER rather
# than naming a field themselves: the DIRTY row is reached precisely when
# `mergeable` was UNKNOWN, so a message hardcoding "mergeable=CONFLICTING"
# reports a value GitHub did not return. CI_MERGE_MERGEABLE and
# CI_MERGE_STATE_STATUS carry the two raw observations alongside it.
ci_probe_mergeable() {
  local pr="$1" repo="$2"
  CI_MERGE_PROBE="unknown"
  CI_MERGE_STATE_STATUS=""
  CI_MERGE_MERGEABLE=""
  CI_MERGE_PROBE_TRIGGER=""
  CI_MERGE_PROBE_REASON=""

  local attempts="${CI_MERGE_PROBE_ATTEMPTS:-3}"
  case "$attempts" in
    ''|*[!0-9]*) attempts=3 ;;
  esac
  if [ "$attempts" -lt 1 ]; then
    attempts=1
  fi

  local i raw rc mergeable="" state=""
  for (( i = 1; i <= attempts; i++ )); do
    rc=0
    # One call for both fields. `// "UNKNOWN"` because either can come back
    # null, and a null would otherwise make jq's string concat fail and be
    # reported as a probe failure rather than as the "not computed yet" it is.
    raw="$(gh pr view "$pr" --repo "$repo" --json mergeable,mergeStateStatus \
             --jq '(.mergeable // "UNKNOWN") + "|" + (.mergeStateStatus // "UNKNOWN")' 2>/dev/null)" || rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$raw" ]; then
      CI_MERGE_PROBE="unknown"
      CI_MERGE_PROBE_REASON="gh pr view --json mergeable,mergeStateStatus failed for PR #$pr (rc=$rc)"
      return 0
    fi
    mergeable="${raw%%|*}"
    state="${raw##*|}"
    CI_MERGE_STATE_STATUS="$state"
    CI_MERGE_MERGEABLE="$mergeable"

    case "$mergeable" in
      CONFLICTING)
        CI_MERGE_PROBE="conflicting"
        CI_MERGE_PROBE_TRIGGER="mergeable=CONFLICTING"
        return 1
        ;;
      MERGEABLE)
        CI_MERGE_PROBE="clear"
        return 0
        ;;
    esac
    if [ "$state" = "DIRTY" ]; then
      # Reached only when `mergeable` did NOT say CONFLICTING -- in practice
      # when it is still UNKNOWN. The trigger records that, so the caller says
      # mergeStateStatus fired rather than claiming GitHub returned a
      # `mergeable` value it never returned.
      CI_MERGE_PROBE="conflicting"
      CI_MERGE_PROBE_TRIGGER="mergeStateStatus=DIRTY"
      return 1
    fi
    if [ "$i" -lt "$attempts" ]; then
      sleep "${CI_MERGE_PROBE_INTERVAL:-2}"
    fi
  done

  CI_MERGE_PROBE="unknown"
  CI_MERGE_PROBE_REASON="GitHub still reports mergeable=${mergeable:-UNKNOWN} mergeStateStatus=${state:-UNKNOWN} for PR #$pr after ${attempts} read(s) — mergeability is computed asynchronously"
  return 0
}

# ── Public: ci_report_conflict <pr> <repo> <head_ref> ───────────────────────
# The single place this codebase says "this branch conflicts with its base".
# Both callers in merge-and-hook.sh -- the pre-wait mergeability probe and the
# post-merge-failure diagnostic -- print through here, so one condition cannot
# grow two phrasings for an operator to have to recognise as the same thing.
#
# The `[merge-and-hook]` prefix is part of the wording being preserved, not an
# oversight: it is what the existing direct-merge path prints. If a second
# caller outside that script ever wants this, parameterise the prefix then.
#
# Never fails the caller: it is a diagnostic, and nothing in it may abort
# before the operator has read it.
ci_report_conflict() {
  local pr="$1" repo="$2" head_ref="${3:-}"
  echo "[merge-and-hook] cause: this branch conflicts with its base and is not mergeable." >&2
  echo "[merge-and-hook] remedy: merge main into the branch and resolve the conflicts, then re-run this script." >&2

  local base_ref
  base_ref="$(gh pr view "$pr" --repo "$repo" --json baseRefName --jq .baseRefName 2>/dev/null || true)"
  if [ -z "$base_ref" ]; then
    base_ref="main"
  fi
  # Best-effort and non-fatal. When the paths cannot be computed we say so AND
  # say why -- a silently missing list reads as "no conflicts".
  ci_conflicting_files "$base_ref" "$head_ref" || true
  if [ -n "$CI_CONFLICT_FILES" ]; then
    echo "[merge-and-hook] conflicting files:" >&2
    printf '%s\n' "$CI_CONFLICT_FILES" | sed 's/^/[merge-and-hook]   /' >&2
  else
    echo "[merge-and-hook] conflicting files: unavailable (${CI_CONFLICT_FILES_REASON:-reason unknown})" >&2
  fi
  return 0
}

# ── Internal: _ci_write_audit_row <path> <kind> <pr> <head_sha> <failing> <run_url> <reason> <ts>
# The actual JSON-build-and-append, given an ALREADY-RESOLVED destination.
# ci_write_audit (below) resolves the path itself via _ci_resolve_audit_dest
# and then calls this. _ci_audit_path's own test-seam note (further down)
# also calls this directly, with the path it already has in hand — it cannot
# ask ci_write_audit / _ci_resolve_audit_dest to resolve the path for it
# without running that resolution a second time for no reason.
_ci_write_audit_row() {
  local path="$1" kind="$2" pr="$3" head_sha="$4" failing="$5" run_url="$6" reason="$7" ts="$8"
  local entry
  entry=$(python3 -c "
import json, sys
print(json.dumps({
    'kind': sys.argv[1],
    'pr': int(sys.argv[2]) if sys.argv[2].isdigit() else sys.argv[2],
    'head_sha': sys.argv[3],
    'failing_checks': sys.argv[4],
    'run_url': sys.argv[5],
    'reason': sys.argv[6],
    'ts': sys.argv[7],
}))
" "$kind" "$pr" "$head_sha" "$failing" "$run_url" "$reason" "$ts" 2>/dev/null)
  [ -z "$entry" ] && return 0

  printf '%s\n' "$entry" >> "$path" 2>/dev/null || true
}

# ── Public: ci_write_audit <kind> <pr> <head_sha> <failing> <run_url> <reason>
# Durable signal (AC-13) + the audited-bypass trail (AC-12), same shape as
# the existing manual_merge_two_gate_bypass row in merge-and-hook.sh.
ci_write_audit() {
  local kind="$1" pr="$2" head_sha="$3" failing="$4" run_url="$5" reason="$6"
  local ts
  ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "")
  _ci_write_audit_row "$(_ci_resolve_audit_dest)" "$kind" "$pr" "$head_sha" "$failing" "$run_url" "$reason" "$ts"
}

# ── Internal: _ci_warn_seam_once <name> ─────────────────────────────────────
# The first time ANY CI-status test seam is consulted in this process, print
# ONE line to stderr naming it. Unlike the audit row below, this does not go
# through _ci_resolve_audit_dest / $CI_STATUS_TEST_AUDIT_FILE at all — stderr
# is a trace a redirect on the audit file cannot also carry away, which is
# the gap D#2643 closes (security review of code-plane #254: the same
# environment that forges a CI pass can point the audit file at /dev/null).
#
# A plain shell variable cannot carry "already warned" out of a $(...)
# command substitution — three of these seams are consulted inside one
# (kill-switch state, head-SHA fetch, check-runs fetch all run as
# `x="$(...)"`), so a variable set inside would be set in the subshell and
# lost the moment it exits, printing once per seam instead of once per
# process. $CI_STATUS_SEAM_MARKER_DIR is keyed on $$ and created once, at
# source time, in the top-level shell — see the block above. $$ is the
# top-level shell's PID even inside a subshell (BASHPID is the subshell's
# own, and would not work here).
#
# Fix round 1 (security review of #272): dedupe is now two separate checks,
# not one. Whether $CI_STATUS_SEAM_MARKER_DIR is genuinely ours was already
# decided, once, at source time — $CI_STATUS_SEAM_MARKER_OWNED. This
# function trusts that decision and never re-derives "is it mine" from the
# marker path's mere existence, which is exactly the confusion the earlier
# version made ("mkdir failed but the path exists" is not evidence this
# process warned anyone). When it is not "1", dedupe cannot work, so every
# call warns — no fallback existence check on the outer path at all.
#
# When it IS "1", "already warned" is a second, independent atomic
# noclobber create — a file INSIDE that owned directory, not the directory
# itself. If the owned directory has stopped being usable by the time a
# seam actually fires (removed, replaced, permissions changed — the same
# race the marker clear/create pair narrows but a single-process shell
# script cannot fully close), that create fails for a reason that is NOT
# "this process already warned", and this still warns rather than trust a
# check it cannot verify. Warn more, never less, is the explicit failure
# direction throughout (D#2643).
_ci_warn_seam_once() {
  local name="$1"
  if [ "${CI_STATUS_SEAM_MARKER_OWNED:-0}" = "1" ] && [ -d "$CI_STATUS_SEAM_MARKER_DIR" ]; then
    local warned="$CI_STATUS_SEAM_MARKER_DIR/warned"
    if ( set -C; : >"$warned" ) 2>/dev/null; then
      :  # first call in this process — fall through and warn
    elif [ -e "$warned" ]; then
      return 0  # this process already warned on an earlier call
    fi
    # else: the create failed for some other reason (directory vanished or
    # went unwritable after source time) — fall through and warn rather
    # than treat an unexplained failure as "already warned".
  fi
  echo "ci-status-check: WARNING: CI-status test seam in use (${name}) — CI gate results in this process come from test overrides, not GitHub" >&2
}

# ── Test-seam audit (D#2028) ────────────────────────────────────────────────
# Deferred from D#2019 on reasoning that inverted the threat model: the seams
# above are only reachable with CI_STATUS_TEST_MODE=1, and that is precisely
# where an in-process actor forging a merge decision would set it — not a
# place the forgery is absent. This writes one ci_status_test_seam_used row
# each time one of the six seams is actually consulted, naming which one.
# That row follows $CI_STATUS_TEST_AUDIT_FILE exactly like the decision it is
# reporting on, so it is not a channel a redirect can't also carry away for
# THIS row — pointing that redirect at /dev/null silences the audit row along
# with everything else. That gap is what _ci_warn_seam_once, above, closes:
# every call here also prints the stderr warning, which does not follow
# $CI_STATUS_TEST_AUDIT_FILE and so cannot be hidden the same way. Closed by
# D#2643 (was tracked separately as D#2627). Purely observational either
# way — no branch here can change check_ci_status's STATUS or exit code.
CI_STATUS_TEST_SEAM_USED_KIND="ci_status_test_seam_used"
_ci_note_seam_used() {
  _ci_warn_seam_once "$1"
  # Goes through ci_write_audit — same redirect-aware destination every other
  # audit row uses — so a caller that also points CI_STATUS_TEST_AUDIT_FILE
  # at a scratch file never has one of these land in the real ledger either.
  ci_write_audit "$CI_STATUS_TEST_SEAM_USED_KIND" "" "" "" "" "$1"
}

# ── Public: ci_note_merge_if_unverified <pr> <sha> [audit_already_written] ──
# D#2271 PR-a fallback half of the streak design. Call this once, right
# after a merge has ACTUALLY succeeded (never on a block/refusal path — those
# already `exit`/return before reaching a merge). It writes
# CI_GATE_UNVERIFIED_MERGE_KIND unless either:
#   1. CI_STATUS_STATE is "pass" — the merge WAS verified, and
#      check_ci_status already wrote the positive marker for it, or
#   2. the caller passes audit_already_written="true" — it already wrote
#      its own row explaining the decline (ci_gate_stood_down,
#      manual_merge_ci_bypass, or any future kind).
# A merge that reaches here satisfying neither condition is exactly what
# "declined to gate" means, regardless of what — if anything — the code
# that let it through calls itself. That is the anti-rot property: nothing
# here checks a name, so nothing needs to be added here when a new bypass
# is invented.
ci_note_merge_if_unverified() {
  local pr="$1" sha="$2" audit_already_written="${3:-false}"
  if [ "$CI_STATUS_STATE" = "pass" ]; then
    return 0
  fi
  if [ "$audit_already_written" = "true" ]; then
    return 0
  fi
  ci_write_audit "$CI_GATE_UNVERIFIED_MERGE_KIND" "$pr" "$sha" "" "" \
    "merge proceeded with CI_STATUS_STATE=${CI_STATUS_STATE:-unset} and no other audit row recorded for it"
}

# ── Internal: _ci_resolve_audit_dest ────────────────────────────────────────
# Where audit rows go. Honours $CI_STATUS_TEST_AUDIT_FILE so a test can point
# the whole trail at a tmpfile. Shared with scripts/set-ci-kill-switch.sh so
# the two writers cannot drift onto different files.
#
# This is the plumbing every writer uses to find its destination — every
# ci_write_audit call routes through here, of any kind, whether it is a real
# event or another seam's own note. Resolving a destination is not itself
# "a seam that changed a gate outcome"; it is what keeps every one of this
# codebase's own test suites off the production ledger, on every write, all
# the time. Fixed in D#2028 fix-round 1: the note used to live here, which
# meant it fired on every write that happened to occur under test mode,
# including the writes made to record one of the OTHER three seams firing —
# a single kill-switch-override consultation would double-count itself, once
# for the real note and once more for the path lookup the note's own write
# needed. See _ci_audit_path below for the note-emitting entry point.
_ci_resolve_audit_dest() {
  if [ -n "${CI_STATUS_TEST_AUDIT_FILE:-}" ]; then
    if [ "${CI_STATUS_TEST_MODE:-}" = "1" ]; then
      printf '%s' "$CI_STATUS_TEST_AUDIT_FILE"
      return 0
    fi
    echo "_ci_audit_path: ignoring CI_STATUS_TEST_AUDIT_FILE — set CI_STATUS_TEST_MODE=1 to honour it" >&2
  fi
  python3 -c "
import sys
sys.path.insert(0, '$_CI_REPO_ROOT')
try:
    from fx_engine.state_paths import AUDIT_LOG
    print(str(AUDIT_LOG))
except Exception:
    print('$_CI_REPO_ROOT/.autonomous-team/audit.jsonl')
" 2>/dev/null || printf '%s' "$_CI_REPO_ROOT/.autonomous-team/audit.jsonl"
}

# ── Public: _ci_audit_path ─────────────────────────────────────────────────
# The seam a test drives DIRECTLY to prove the redirect itself took effect
# (tests/test_ci_status_check.sh CS-25d) — distinct from _ci_resolve_audit_dest
# above, which every ordinary write (real event or another seam's note) uses
# internally and which never notes anything. Calling this function, rather
# than routing through ci_write_audit's internal resolution, is what "using
# the audit-path seam" means here.
#
# The row this writes follows $CI_STATUS_TEST_AUDIT_FILE like every other row
# in test mode — it is not a channel a redirect can't also carry away. D#2643
# closes that (was the open question tracked as D#2627): the
# _ci_warn_seam_once call below prints a stderr line for this seam too, and
# stderr does not follow $CI_STATUS_TEST_AUDIT_FILE, so a decision made
# through this seam now has a trace that survives the redirect being pointed
# at /dev/null.
_ci_audit_path() {
  local path
  path="$(_ci_resolve_audit_dest)"
  if [ -n "${CI_STATUS_TEST_AUDIT_FILE:-}" ] && [ "${CI_STATUS_TEST_MODE:-}" = "1" ]; then
    _ci_warn_seam_once "_ci_audit_path"
    # Write directly to the already-known path (never call back into
    # ci_write_audit / _ci_resolve_audit_dest here — both already ran above;
    # doing it again would just repeat the same resolution).
    _ci_write_audit_row "$path" "$CI_STATUS_TEST_SEAM_USED_KIND" "" "" "" "" \
      "_ci_audit_path" "$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "")"
  fi
  printf '%s' "$path"
}
