#!/usr/bin/env bash
# run-pr-tests.sh PR_NUMBER
#
# Detect which test suites a PR touches and run them.
# Outputs a JSON object to stdout:
#   { "routing": [{file, suite}, ...], "tests_run": [{command, exit_code, duration_seconds}, ...],
#     "measured_tree": {path, head_sha, pr_head_sha} }
# Before anything else, the script resolves the PR's head sha (`gh pr view
# --json headRefOid`) and refuses (exit 6, no suite run) unless this tree's
# HEAD is that commit or a descendant of it — otherwise a suite result would
# describe a tree that never contained the PR at all (D#2365: this script
# used to test "whatever tree it happens to be invoked from" regardless of
# what the PR actually changed). `measured_tree` names the tree and both shas
# on every path that can emit a `tests_run` block, so a result is never
# ambiguous about which tree it measured.
# `routing` has one entry per changed file naming whichever suite claimed it,
# or `null` if none did (also named on stderr) — a reader can tell "was my
# change tested?" from the output alone, instead of trusting a green exit
# (D#2132: a bash-suite change routed to a pytest sweep that never collected
# it produced the same `{"tests_run":[]}`/exit-0 shape as a real pass).
# If this process is terminated (TERM/INT — e.g. an enclosing `timeout`) before
# every routed suite finishes, the same shape is still emitted on stdout for
# whichever suites had already completed, with an added "partial": true field
# (D#2177: a bounded run used to discard everything on a kill, turning a
# partial success into the same zero-bytes silence D#2132 was filed about). A
# normally-completing run never sets that field true.
# Exits 0 if all suites pass (or none were detected), non-zero if any fail —
# but that exit code is not, and is not made to be, an authoritative
# PR-pass/fail signal (the tree-wide pytest baseline has unrelated failures).
# Exits 6 if the tree guard above refuses, before any suite is chosen or run.
# 6 is not "a code no suite uses" in any absolute sense — no fixed code can
# promise that, because run_suite below passes through the exact exit code of
# whatever it runs (AGGREGATE_EXIT=$exit_code), and this script has no control
# over what a routed suite exits with. What 6 actually buys: it sits outside
# pytest's own documented exit-code range — 0 all passed, 1 tests failed, 2
# execution interrupted, 3 internal error, 4 usage error, 5 no tests collected
# — so a pytest internal error (a plugin crash, a fixture blowup, an
# interrupted worker, all things this host's DuckDB-lock and
# orphaned-pytest-process history has actually produced) can never surface as
# the same top-level code as a guard refusal. That collision is exactly what
# the previous choice of exit 3 produced: pytest documents 3 as its own
# INTERNAL_ERROR, so a pytest crash and "wrong tree" were indistinguishable by
# exit code alone. 6 removes that specific, measured collision — it is not a
# guarantee that no other process could ever also exit 6.
#
# Detection rules (by PR diff files):
#   fx_engine/** or tests/**/*.py   → python3 -m pytest (whatever test dirs exist),
#                                    bounded by RUN_PR_TESTS_PYTEST_TIMEOUT (default
#                                    900s) with AUTONOMOUS_TEAM_STATE_DIR exported to
#                                    a scratch dir for the child process
#   hooks/**/*.py, scripts/**/*.py → suite "pytest-targeted", in the engine's own
#                                    tree only: the tests that import, load or run
#                                    the file, test_<name>.py, and tests/*.sh that
#                                    run it (scripts/lib/gate1_tests_for.py); a
#                                    changed test file there runs itself. Not the
#                                    whole suite: that runs after the merge. No
#                                    such test, or a denylisted shell suite: the
#                                    change stays unrouted.
#   tests/*.sh (top-level)         → bash tests/<name>.sh, self-routed (see the
#                                    third case block below) — does NOT also
#                                    trigger pytest (D#2177; it used to, because
#                                    the tests/**/*.py pattern above used to be
#                                    tests/** and matched .sh files too).
#                                    Denylisted files are reported skipped with
#                                    a reason instead of run.
#   tests/lib/**, tests/fixtures/** (non-Python) → unrouted on purpose: no
#                                    suite claims non-Python fixtures/helpers,
#                                    so they show up as suite:null in `routing`
#                                    and are named on stderr rather than
#                                    silently dropped (D#2177 side effect).
#   dashboard/**                  → npm install + npm run test + npm run test:e2e
#   tui/** or root *.spec.ts      → cd tui && npm run test (if script exists)
#   dashboard_tui/**              → tui-tester pre-merge sweep (blocks on error-severity findings)
#
# Customer repos: when the PR's BASE (--pr-base-sha, merge-base with the tree)
# carries .autonomous-team/engine-install.json (an installed project, not the
# engine's own repo) the engine routing above matches nothing, so the
# project's own files instead route to suite "project-tests" and the BASE's
# declared command runs against the PR tree (detection order in
# scripts/lib/project_test_command.py: tests.command in
# .autonomous-team/config.json, package.json scripts.test, pytest, cargo, go),
# bounded by RUN_PR_TESTS_PROJECT_TIMEOUT (default 900s, install + test share
# it) with the same scratch AUTONOMOUS_TEAM_STATE_DIR, no keys or tokens (that
# goes for every suite, see below) and an empty GH_CONFIG_DIR. The gate is read from the base only: without a base sha
# project mode is OFF, and a PR that changes the stamp or the detected command
# gets no project run (a person must merge it). Engine-owned paths (the base's
# .autonomous-team/engine-files.json, fx_engine/) keep engine routing. A
# project suite's exit 6 is reported as 1. A project that declares nothing keeps the old
# result (files unrouted, so the Gate 1 receipt check fails closed as
# `unrouted`); stderr and a top-level `project_tests` field say so. The
# receipt's head_reported key set is fixed, so that field is not copied there.
# On the engine's own repo none of this runs: routing is unchanged.
#
# Usage:
#   bash scripts/run-pr-tests.sh 371
#   TESTS_JSON=$(bash scripts/run-pr-tests.sh 371)
#   EXIT_CODE=$?
#
# Optional flags (D#2566 PR-1), all unset by default and byte-identical to
# the above when omitted:
#   --pr-head-sha SHA           skip the `gh pr view` tree-guard lookup
#   --changed-files-from FILE   skip the `gh pr diff` changed-file lookup;
#                                read FILE (one path per line) instead
#   --manifest-out PATH         also write the final JSON manifest to PATH,
#                                independent of stdout
#   bash scripts/run-pr-tests.sh 371 --pr-head-sha abc...123 \
#     --changed-files-from /tmp/files.txt --manifest-out /tmp/manifest.json

set -euo pipefail

# Set only further down. Taken from the environment, the first names a folder
# that is deleted after the pytest arm, the second a function that rewrites a
# suite's exit code.
_BASELINE_DIR=""
RUN_SUITE_POST_FN=""

# A variable whose name no shell can hold (a-b_TOKEN, npm's //registry/:_authToken)
# cannot be unset from here, so it would reach every test. Start over without them.
mapfile -d '' -t _ODD_ENV < <(python3 -I -c 'import os, re, sys
for name in os.environ:
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
        sys.stdout.write("-u\0" + name + "\0")')
if [ ${#_ODD_ENV[@]} -gt 0 ]; then
  printf '[run-pr-tests] removed a variable whose name no shell can hold: %q\n' "${_ODD_ENV[@]}" | grep -v -- ': -u$' >&2 || true
  exec env "${_ODD_ENV[@]}" bash "${BASH_SOURCE[0]}" "$@"
fi

# JSON-escape a string for embedding as a JSON string literal.
_json_str() {
  printf '%s' "$1" | python3 -I -c 'import json,sys; print(json.dumps(sys.stdin.read()))'
}

# PR_NUMBER is the sole positional argument. Optional flags (D#2566
# PR-1) let a caller that already knows the answer skip this script's own
# `gh` calls entirely — the caller-imposed design a contained uid needs,
# since a contained uid holds no `gh` credential:
#   --pr-head-sha SHA            skip the `gh pr view` tree-guard lookup
#   --changed-files-from FILE    skip the `gh pr diff` / `gh pr view --json
#                                 files` changed-file lookup; read FILE
#                                 (one path per line) instead
#   --manifest-out PATH          also write the final JSON manifest to PATH,
#                                 independent of stdout (D#2566 item 3) —
#                                 stdout keeps carrying exactly what it
#                                 always has, unchanged
# None of these flags is required by any existing caller, and leaving all
# three unset is byte-identical to prior behaviour.
PR_NUMBER=""
PR_HEAD_SHA_ARG=""
PR_BASE_SHA_ARG=""
NO_PR_BASE=false
COMPARE_BASE_ARG=""
CHANGED_FILES_FROM=""
MANIFEST_OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --pr-head-sha)
      PR_HEAD_SHA_ARG="${2:-}"
      shift 2
      ;;
    --pr-base-sha)
      PR_BASE_SHA_ARG="${2:-}"
      shift 2
      ;;
    --no-pr-base)
      # The caller already tried to resolve the base and doubted it (gate1-invoke
      # on a stacked PR it could not place): do not derive one here.
      NO_PR_BASE=true
      shift
      ;;
    --compare-base)
      # Only for gates.gate1_pytest_baseline: the default branch's tip, as the
      # caller read it.
      COMPARE_BASE_ARG="${2:-}"
      shift 2
      ;;
    --changed-files-from)
      CHANGED_FILES_FROM="${2:-}"
      shift 2
      ;;
    --manifest-out)
      MANIFEST_OUT="${2:-}"
      shift 2
      ;;
    -*)
      echo "run-pr-tests: unknown option: $1" >&2
      exit 1
      ;;
    *)
      if [ -z "$PR_NUMBER" ]; then
        PR_NUMBER="$1"
      else
        echo "run-pr-tests: unexpected extra argument: $1" >&2
        exit 1
      fi
      shift
      ;;
  esac
done

if [ -z "$PR_NUMBER" ]; then
  echo "Usage: $0 PR_NUMBER [--pr-head-sha SHA] [--changed-files-from FILE] [--manifest-out PATH] [--pr-base-sha SHA | --no-pr-base]" >&2
  exit 1
fi

# _emit_manifest_out JSON — writes JSON to $MANIFEST_OUT (atomically, via a
# same-directory temp file) when set; a no-op otherwise. Called alongside
# every stdout manifest emission below so a caller never has to parse the
# manifest back out of a stream head-authored suite output can also write
# to (D#2566 item 3). Defined early so it is available before the
# termination trap (which also emits a manifest) is armed.
_emit_manifest_out() {
  [ -n "$MANIFEST_OUT" ] || return 0
  local out_dir tmp
  out_dir="$(dirname "$MANIFEST_OUT")"
  tmp="$(mktemp "${out_dir}/.manifest.XXXXXX" 2>/dev/null)" || tmp="$(mktemp)"
  printf '%s\n' "$1" > "$tmp"
  mv -f "$tmp" "$MANIFEST_OUT"
}

# Determine repo root — support being called from any cwd
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# RUN_PR_TESTS_TREE_ROOT decouples which tree the suites run against from
# which copy of this script is executing (D#2560 item 1) — a caller can run
# this script from an operator-side location while pointing the suites at a
# separately-provisioned PR-head tree. Unset (the default) is
# byte-identical to prior behaviour: this script's own parent dir.
REPO_ROOT="$(cd "${RUN_PR_TESTS_TREE_ROOT:-$SCRIPT_DIR/..}" && pwd)"
# shellcheck source=scripts/lib/repo-resolve.sh
source "$SCRIPT_DIR/lib/repo-resolve.sh"
# shellcheck source=scripts/lib/pr-base-derive.sh
source "$SCRIPT_DIR/lib/pr-base-derive.sh"
# shellcheck source=scripts/lib/worktree-ground-check.sh
source "$SCRIPT_DIR/lib/worktree-ground-check.sh"
# The PR file list is a code-plane read; an empty slug would silently answer
# from the checkout's origin remote, so refuse before `gh` runs.
REPO="$(_require_code_repo "run-pr-tests")" || exit 1

# Tree guard (D#2365): before doing any routing work, confirm this tree
# actually contains the PR being asked about. Placed before the changed-file
# fetch so a refusal costs one `gh` call, not a full routing pass.
# --pr-head-sha (D#2566) bypasses the `gh pr view` call entirely when the
# caller already resolved it — the guard itself (below) is unchanged either
# way, so a wrong caller-supplied sha still refuses exactly as a wrong
# gh-resolved one would.
if [ -n "$PR_HEAD_SHA_ARG" ]; then
  PR_HEAD_SHA="$PR_HEAD_SHA_ARG"
else
  PR_HEAD_SHA="$(gh pr view "$PR_NUMBER" --repo "$REPO" --json headRefOid --jq '.headRefOid' 2>/dev/null || true)"
fi
if [ -z "$PR_HEAD_SHA" ]; then
  echo "[run-pr-tests] could not resolve PR #$PR_NUMBER's head sha (gh pr view --repo $REPO --json headRefOid, or pass --pr-head-sha) -- refusing to guess which tree to test" >&2
  exit 6
fi
TREE_HEAD_SHA="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || true)"
if [ -z "$TREE_HEAD_SHA" ]; then
  echo "[run-pr-tests] could not resolve this tree's HEAD sha at $REPO_ROOT -- refusing to guess which tree to test" >&2
  exit 6
fi
_TREE_GUARD_RC=0
git -C "$REPO_ROOT" merge-base --is-ancestor "$PR_HEAD_SHA" "$TREE_HEAD_SHA" 2>/dev/null || _TREE_GUARD_RC=$?
if [ "$_TREE_GUARD_RC" -ne 0 ]; then
  if [ "$_TREE_GUARD_RC" -eq 128 ]; then
    echo "[run-pr-tests] refusing: PR #$PR_NUMBER head $PR_HEAD_SHA is not in this tree's object graph at all (tree HEAD $TREE_HEAD_SHA) -- these are likely two repos with no shared history (D#2437); run this from a tree that actually holds the PR's commits, or from the executor's own worktree" >&2
  else
    echo "[run-pr-tests] refusing: this tree's HEAD $TREE_HEAD_SHA does not contain PR #$PR_NUMBER's head $PR_HEAD_SHA -- run this from a worktree at the PR head, or from the executor's own worktree" >&2
  fi
  exit 6
fi
MEASURED_TREE_JSON="$(python3 -I -c'import json,sys; print(json.dumps({"path": sys.argv[1], "head_sha": sys.argv[2], "pr_head_sha": sys.argv[3]}))' "$REPO_ROOT" "$TREE_HEAD_SHA" "$PR_HEAD_SHA")"

# Suites denylisted from the generic tests/*.sh auto-run rule below (D#2132
# PR-b, triaged by D#2152). A denylisted file still appears in `routing`,
# marked skipped with this reason — it is never silently dropped.
#
# Grammar (D#2152 Spec item 1, enforced by tests/test_bash_suite_denylist_grammar.sh):
#   <path>:<class>(<argument>) — <one-line evidence>
# <class> is exactly one of:
#   bug(D#N)        — a filed, open [Bug] Discussion tracks a real defect.
#                      Exit condition: the cited Discussion's fix merges.
#   host-env(<dep>) — this host is missing or contends for a dependency the
#                      suite needs (a binary, a port, a green tree-wide
#                      pytest baseline). Exit condition: the named dependency
#                      leaves the suite (installed, freed, or the suite stops
#                      needing it).
#   slow(<measured>s > <bound>s) — the suite legitimately exceeds the bound
#                      RUN_PR_TESTS_BASH_TIMEOUT (RUN_PR_TESTS_BASH_TIMEOUT
#                      default 120s, not 20s) actually applies. Exit
#                      condition: the suite fits inside that bound.
#   flaky(<evidence>) — the suite's outcome is nondeterministic across runs.
#                      Exit condition: the nondeterminism is fixed, or its
#                      cause is found and it is reclassified bug(D#N).
#   obsolete(archive/<dir>) — the suite tests something that no longer
#                      exists; the file itself was git mv'd to that archive
#                      path. Exit condition: the path leaves this array with
#                      the archived file (nothing to remove separately).
#
# Reconciled OFF this list under D#2152 item 8 (each entry read "measured
# timeout >20s on this host", but the runner's real RUN_PR_TESTS_BASH_TIMEOUT
# default is 120s, not 20s): all five completed well inside 120s with 0
# failures, so a slow(...) classification could not be justified.
#   tests/test_dashboard_server_no_llm.sh — rc=0 dur=24s  7 passed, 0 failed
#   tests/test_loop_bootstrap.sh          — rc=0 dur=29s 22 passed, 0 failed
#   tests/test_loop_phased_step5.sh       — rc=0 dur=41s 100 passed, 0 failed
#   tests/test_scheduler_dispatcher.sh    — rc=0 dur=38s 16 passed, 0 failed
#   tests/test_spawn_agent_start_run.sh   — rc=0 dur=23s 25 passed, 0 failed
BASH_SUITE_DENYLIST=(
  "tests/test_append_loop_metrics.sh:bug(D#2166) — missing field: ts; appended row carries key 'timestamp', not 'ts'"
  "tests/test_dashboard_lifecycle.sh:host-env(dashboard ports) — reconciled against the real 120s bound (dur=79s, still fails): Vite dev server did not respond on port 5273 within 30s"
  "tests/test_dial_bypass_coverage.sh:bug(D#2167) — FAIL B4: graphql mutation from worktree — expected exit 2 (blocked), got exit 0"
  "tests/test_execve_fence.sh:host-env(pyseccomp) — claude_execve_fence: FATAL: pyseccomp not installed — fence required"
  "tests/test_loop_merge_sha_pin.sh:flaky(inconsistent across repeat runs) — measured fail on this host, inconsistent across repeat runs on this host"
  "tests/test_post_agent_hook_substrate.sh:flaky(timed out some runs, passed at 16s others) — measured right at the old 20s bound; timed out on some runs, passed at 16s on others"
  "tests/test_preflight_full.sh:host-env(pytest baseline) — preflight-full.sh runs pytest; tree-wide baseline is 67 failed / 23 errors on this host even with AUTONOMOUS_TEAM_STATE_DIR exported (D#2132 non-goal)"
  "tests/test_run_pr_tests_routing.sh:flaky(d2177 item4/5 TERM-vs-SIGKILL race under load) — run_script_bounded's outer kill-after races _kill_tree plus manifest emission against the enclosing timeout's SIGKILL; measured 3/8 fail at kill-after=3s under load 34, 1/8 still failed at 5s, 0/8 at 10s (load 15-35, 8 trials per setting, interleaved A/B) — default widened to 5s to match this repo's own --kill-after=5s bounded-run convention, but the race narrows rather than closes at any fixed margin, so it is inherent to SIGKILL semantics on a loaded host, not a routing-logic defect"
  "tests/test_spawn_agent_file_scope.sh:bug(D#2153) — 8 passed / 2 failed: suite's own git stub matches only when \$1 == worktree, but scripts/lib/worktree-claims.sh now invokes git -C <root> worktree list --porcelain, so \$1 is -C and the stub no longer matches; fixing this means editing the test body, which D#2153's scope restriction on this file forbids"
  "tests/test_start_dashboard.sh:host-env(dashboard ports) — ports still bound after stop: fx_engine/api.py:18099 fx_engine/server.py:8765 dashboard/server.py:8420 Vite:5173"
  "tests/test_start_dashboard_sh.sh:host-env(dashboard ports) — reconciled against the real 120s bound (dur=26s, still fails): same ports-bound-after-stop failure as test_start_dashboard.sh"
)
_bash_suite_denylist_reason() {
  local target="$1" entry
  for entry in "${BASH_SUITE_DENYLIST[@]}"; do
    [ "${entry%%:*}" = "$target" ] && { printf '%s' "${entry#*:}"; return 0; }
  done
  return 1
}

# Collect changed files in the PR. --changed-files-from (D#2566) bypasses
# both `gh` calls when the caller already resolved the list — this is the
# other half of "the contained uid needs no credential": paired with
# --pr-head-sha above, this script makes zero `gh` invocations.
if [ -n "$CHANGED_FILES_FROM" ]; then
  if [ ! -f "$CHANGED_FILES_FROM" ]; then
    echo "[run-pr-tests] --changed-files-from $CHANGED_FILES_FROM does not exist" >&2
    exit 1
  fi
  CHANGED_FILES="$(cat "$CHANGED_FILES_FROM")"
else
  CHANGED_FILES=$(gh pr diff "$PR_NUMBER" --repo "$REPO" --name-only 2>/dev/null || true)
  if [ -z "$CHANGED_FILES" ]; then
    # Try fetching via REST if diff --name-only fails (e.g. closed PR)
    CHANGED_FILES=$(gh pr view "$PR_NUMBER" --repo "$REPO" --json files --jq '[.files[].path] | .[]' 2>/dev/null || true)
  fi
fi

if [ -z "$CHANGED_FILES" ]; then
  _EARLY_MANIFEST="{\"routing\":[],\"tests_run\":[],\"measured_tree\":$MEASURED_TREE_JSON}"
  echo "$_EARLY_MANIFEST"
  _emit_manifest_out "$_EARLY_MANIFEST"
  exit 0
fi

# Customer repo (installed project): see header. The gate (is this a customer
# repo, which command) is read from the PR's BASE, never from the head tree:
# a PR must not choose the command that gates it. No --pr-base-sha means
# project mode stays OFF (fail closed). If the head changes the install stamp
# or the detected command, project mode is also OFF for this PR and its files
# stay on the engine routing (unrouted for a project's own files): the first
# PR that introduces or changes a test command needs a person to merge it.
PROJECT_MODE=false
PROJECT_GATE_CHANGED=false
PROJECT_ARM=none
PROJECT_TESTS_JSON=""
PROJECT_INSTALL_ARGV=()
PROJECT_TEST_ARGV=()
PROJECT_OWNED=()
_PTC="$SCRIPT_DIR/lib/project_test_command.py"
_PROJECT_BASE=""
# A bare `run-pr-tests.sh N` (no --pr-base-sha) used to leave project mode off on
# customer repos, so no receipt could ever show a real project-tests run (engine
# E2E bug 72 follow-up). Derive the base the way gate1-invoke does: the PR's own
# base when it targets the default branch, else the default branch tip (a stacked
# PR's gate is never read from its parent). Any failed lookup leaves it empty,
# which keeps project mode off (fail closed).
_STAMPED=false
[ ! -f "$REPO_ROOT/.autonomous-team/engine-install.json" ] || _STAMPED=true
# Two repositories: the code tree has no engine files, so the install stamp and
# the test command come from the plans repository as pushed, fetched here.
_PLANS_ARGS=()
if [ -f "$SCRIPT_DIR/lib/two_repo_gate.py" ]; then
  _PLANS_OUT="$(python3 -I "$SCRIPT_DIR/lib/two_repo_gate.py" plans)" || exit 1
  if [ -n "$_PLANS_OUT" ]; then
    mapfile -t _PLANS_LINES <<<"$_PLANS_OUT"
    _PLANS_ARGS=(--plans "${_PLANS_LINES[0]}" "${_PLANS_LINES[1]}")
    _STAMPED=true
  fi
fi
if [ -z "$PR_BASE_SHA_ARG" ] && [ "$NO_PR_BASE" != true ] && [ "$_STAMPED" = true ]; then
  PR_BASE_SHA_ARG="$(pr_base_derive "$PR_NUMBER" "$REPO")"
  [[ "$PR_BASE_SHA_ARG" =~ ^[0-9a-f]{40}$ ]] || PR_BASE_SHA_ARG=""
fi
if [ -n "$PR_BASE_SHA_ARG" ] && ! [[ "$PR_BASE_SHA_ARG" =~ ^[0-9a-f]{40}$ ]]; then
  echo "[run-pr-tests] --pr-base-sha is not 40 hex characters; project tests stay off (fail closed)" >&2
elif [ -n "$PR_BASE_SHA_ARG" ]; then
  _PROJECT_BASE="$(git -C "$REPO_ROOT" merge-base "$PR_BASE_SHA_ARG" "$TREE_HEAD_SHA" 2>/dev/null || true)"
fi
# Every suite below runs the pull request's code: the project's own command, and
# the engine's suites, to which a pull request can add files. So the whole run
# loses keys and tokens here, after the last `gh` call. This is tidying up, not
# a fence: the tests run as the same user and could read the parent process's
# environment, or files in the home folder.
# python3 lists the names: not every bash has the completion builtin, and a list
# that silently came out empty removed nothing. No list, no run.
if ! _ENV_NAMES="$(python3 -I -c 'import os; print("\n".join(os.environ))')" || [ -z "$_ENV_NAMES" ]; then
  echo "run-pr-tests: cannot list the environment variables, so keys and tokens cannot be removed; no test is run" >&2
  exit 1
fi
# tests.keep_env in the BASE's config, never the pull request's.
_PROJECT_KEEP=""
if [ -n "$_PROJECT_BASE" ]; then
  _PROJECT_KEEP="$(python3 -I "$_PTC" "$REPO_ROOT" --base "$_PROJECT_BASE" ${_PLANS_ARGS[@]+"${_PLANS_ARGS[@]}"} keep-env)" || exit 1
fi
[ -z "$_PROJECT_KEEP" ] || echo "[run-pr-tests] tests.keep_env (base config) leaves these in the test environment: $_PROJECT_KEEP" >&2
_ENV_REMOVED=()
# scheme://user:password@host, whatever the variable is called.
_URL_WITH_PASSWORD='[A-Za-z][A-Za-z0-9+.-]*://[^/?#[:space:]]*:[^/?#[:space:]]*@'
while IFS= read -r _v; do
  case " $_PROJECT_KEEP " in *" $_v "*) continue ;; esac
  # Only a name this shell holds can be read or unset (the others are gone, see the top).
  [[ "$_v" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && [ -n "${!_v+set}" ] || continue
  _drop=false
  case "${_v^^}" in
    # Secrets by name, also under a public prefix.
    *_TOKEN | *_API_KEY | *_SECRET | *_SECRET_KEY | *_ACCESS_KEY | *_PASSWORD | *_PASSWD | *_PAT | *_CREDENTIALS | *_DSN | \
      PGPASSWORD | *DATABASE_URL* | REDIS_URL | POSTGRES_URL | MONGODB_URI | MYSQL_URL) _drop=true ;;
    # Meant to be public, or only says where something is.
    NEXT_PUBLIC_* | VITE_* | REACT_APP_* | PUBLIC_* | EXPO_PUBLIC_* | NUXT_PUBLIC_* | GATSBY_*) ;;
    *_PUBLIC_KEY | *_PUBLISHABLE_KEY | *_ANON_KEY | CACHE_KEY | SORT_KEY | PARTITION_KEY | IDEMPOTENCY_KEY) ;;
    AWS_REGION | AWS_PROFILE | AWS_ENDPOINT_URL | AWS_CA_BUNDLE | *_BASE_URL | GH_REPO | GH_CONFIG_DIR) ;;
    # BASH_ENV and ENV would let a child shell load the exports again.
    *_KEY | ANTHROPIC_* | OPENAI_* | AWS_* | GH_* | SSH_AUTH_SOCK | BASH_ENV | ENV) _drop=true ;;
  esac
  if [ "$_drop" = false ] && ! [[ "${!_v}" =~ $_URL_WITH_PASSWORD ]]; then
    continue
  fi
  if ! unset -v "$_v" 2>/dev/null; then
    echo "run-pr-tests: cannot remove $_v from the environment; no test is run" >&2
    exit 1
  fi
  _ENV_REMOVED+=("$_v")
done <<<"$_ENV_NAMES"
[ ${#_ENV_REMOVED[@]} -eq 0 ] || echo "[run-pr-tests] removed from the environment before any test runs: ${_ENV_REMOVED[*]}" >&2
# In an installed project the engine's suites get no gh login and no live state either.
# The base says whether it is one, never the pull request's own tree; with no base
# it counts as one.
_SUITE_STATE_DIR=""
if [ -z "$_PROJECT_BASE" ] ||
   [ "$(python3 -I "$_PTC" "$REPO_ROOT" --base "$_PROJECT_BASE" ${_PLANS_ARGS[@]+"${_PLANS_ARGS[@]}"} stamped 2>/dev/null)" != no ]; then
  # The record of flaky tests stays where it was: it has to outlive this run.
  if [ -z "${FLAKY_HISTORY_PATH:-}" ]; then
    FLAKY_HISTORY_PATH="$(python3 -I -c 'import sys
sys.path.insert(0, sys.argv[1])
from fx_engine.flaky_sentinel import _history_path
print(_history_path())' "$SCRIPT_DIR/.." 2>/dev/null)" || FLAKY_HISTORY_PATH=""
    [ -z "$FLAKY_HISTORY_PATH" ] || export FLAKY_HISTORY_PATH
  fi
  _SUITE_STATE_DIR=$(mktemp -d)
  mkdir -p "$_SUITE_STATE_DIR/gh-empty"
  export GATE1_NO_GH=1 GH_CONFIG_DIR="$_SUITE_STATE_DIR/gh-empty" AUTONOMOUS_TEAM_STATE_DIR="$_SUITE_STATE_DIR"
fi

if [ -z "$_PROJECT_BASE" ]; then
  if [ -f "$REPO_ROOT/.autonomous-team/engine-install.json" ]; then
    echo "[run-pr-tests] project tests off: no resolvable --pr-base-sha, so the gate cannot be read from the base (fail closed); files route by the engine layout" >&2
  fi
else
  _PTC_RC=0
  _PROJECT_GATE="$(python3 -I "$_PTC" "$REPO_ROOT" --base "$_PROJECT_BASE" --head "$TREE_HEAD_SHA" ${_PLANS_ARGS[@]+"${_PLANS_ARGS[@]}"} gate)" || _PTC_RC=$?
  # Exit 2 is a test command nothing can read (already said on stderr). Carry
  # that into the receipt, so the merge can say why it refuses.
  if [ "$_PTC_RC" -eq 2 ]; then
    _PROJECT_GATE=unreadable
  elif [ "$_PTC_RC" -ne 0 ]; then
    exit 1
  fi
  case "$_PROJECT_GATE" in
    unreadable)
      PROJECT_GATE_CHANGED=true
      PROJECT_TESTS_JSON=',"project_tests":{"detected":false,"gate_unreadable":true}'
      ;;
    changed:*)
      # Every changed file routes to nothing (engine routing is skipped too)
      # and the manifest is marked partial, which the receipt check always
      # refuses: no receipt can authorize a PR that edits its own gate.
      PROJECT_GATE_CHANGED=true
      echo "[run-pr-tests] the PR changes its own test command (${_PROJECT_GATE#changed:}); no suite is run, every file stays unrouted and the receipt is marked partial -- a person must merge it" >&2
      PROJECT_TESTS_JSON=',"project_tests":{"detected":false,"gate_changed":true}'
      ;;
    ok)
      PROJECT_ARM="$(python3 -I "$_PTC" "$REPO_ROOT" --base "$_PROJECT_BASE" ${_PLANS_ARGS[@]+"${_PLANS_ARGS[@]}"} arm)" || exit 1
      if [ "$PROJECT_ARM" = "none" ]; then
        echo "[run-pr-tests] this project declares no tests (no tests.command in .autonomous-team/config.json, no package.json test script, no pytest config, no Cargo.toml/go.mod) -- nothing to run; files stay unrouted and Gate 1 will not pass on this PR. Add this key to .autonomous-team/config.json, keep the others, and commit it: \"tests\": {\"command\": [\"npm\", \"test\"]}" >&2
        # Two repositories: a command in the folder counts only once pushed.
        [ ${#_PLANS_ARGS[@]} -eq 0 ] ||
          python3 -I "$SCRIPT_DIR/lib/two_repo_gate.py" missing "${_PLANS_ARGS[1]}" >&2 || true
        PROJECT_TESTS_JSON=',"project_tests":{"detected":false,"arm":"none","note":"project declares no tests"}'
      else
        PROJECT_MODE=true
        mapfile -d '' PROJECT_INSTALL_ARGV < <(python3 -I "$_PTC" "$REPO_ROOT" --base "$_PROJECT_BASE" ${_PLANS_ARGS[@]+"${_PLANS_ARGS[@]}"} install)
        mapfile -d '' PROJECT_TEST_ARGV < <(python3 -I "$_PTC" "$REPO_ROOT" --base "$_PROJECT_BASE" ${_PLANS_ARGS[@]+"${_PLANS_ARGS[@]}"} test)
        mapfile -d '' PROJECT_OWNED < <(python3 -I "$_PTC" "$REPO_ROOT" --base "$_PROJECT_BASE" ${_PLANS_ARGS[@]+"${_PLANS_ARGS[@]}"} owned)
        PROJECT_TESTS_JSON="$(python3 -I -c'import json,sys; print(",\"project_tests\":"+json.dumps({"detected":True,"arm":sys.argv[1],"gate_from":"base","command":sys.argv[2:]}))' "$PROJECT_ARM" "${PROJECT_TEST_ARGV[@]}")"
        echo "[run-pr-tests] customer repo: running the base's project tests via $PROJECT_ARM (${PROJECT_TEST_ARGV[*]}) against the PR tree" >&2
      fi
      ;;
  esac
fi
# Engine-owned paths (the base's ownership manifest, plus fixed engine dirs)
# keep engine routing on a customer repo: a project's own suite never "covers"
# an edit to the installed gate scripts or trust modules.
declare -A _PROJECT_OWNED_SET=()
for _o in "${PROJECT_OWNED[@]}"; do _PROJECT_OWNED_SET["$_o"]=1; done
_is_engine_owned() {
  case "$1" in
    fx_engine/*|.fulcrumaxe/*|.autonomous-team/engine-*) return 0 ;;
  esac
  [ -n "${_PROJECT_OWNED_SET[$1]:-}" ]
}

# The project's test router (docs/project-hooks.md): a script of the trusted
# main checkout, never of the tree under test, that says which changed files it
# runs the tests for, and later runs them. It is a check: configured and unusable
# refuses the whole run. Without the library the router only adds nothing: what
# it would have taken stays unrouted or goes to the project's test command.
ROUTER="" _ROUTER_ROOT="" ROUTER_FILES=()
declare -A _ROUTER_CLAIMS=()
_PH_RC=1
if [ -f "$SCRIPT_DIR/lib/project-hooks.sh" ]; then
  # shellcheck source=scripts/lib/project-hooks.sh
  source "$SCRIPT_DIR/lib/project-hooks.sh"
  _PH_RC=0
  _ROUTER_ROOT="$(ph_root)" && { ROUTER="$(ph_path "$_ROUTER_ROOT" test_router)" || _PH_RC=$?; } || _PH_RC=2
fi
if [ "$_PH_RC" -gt 1 ]; then
  echo "[run-pr-tests] whether this project has a test router cannot be read; no test is run" >&2
  exit 1
fi
if [ -n "$ROUTER" ] && [ "$PROJECT_GATE_CHANGED" != true ]; then
  if [ ! -f "$ROUTER" ]; then
    echo "[run-pr-tests] project_hooks.test_router names a file that is not there; no test is run" >&2
    exit 1
  fi
  _ROUTER_LIST="$(mktemp)"
  printf '%s\n' "$CHANGED_FILES" >"$_ROUTER_LIST"
  _ROUTER_OUT="$(ph_run "$_ROUTER_ROOT" "$ROUTER" route "$_ROUTER_LIST" </dev/null)" || {
    echo "[run-pr-tests] the project's test router failed (route, exit $?); no test is run" >&2
    exit 1
  }
  while IFS= read -r _f; do
    while [[ "$_f" == *//* ]]; do _f="${_f//\/\//\/}"; done
    while [[ "$_f" == ./* ]]; do _f="${_f#./}"; done
    [ -n "$_f" ] || continue
    if ! grep -qxF -- "$_f" "$_ROUTER_LIST"; then
      echo "[run-pr-tests] the project's test router claims a file the change does not have; no test is run" >&2
      exit 1
    fi
    _ROUTER_CLAIMS["$_f"]=1
  done <<<"$_ROUTER_OUT"
  rm -f "$_ROUTER_LIST"
  # Its tests may take longer than a customer project's: the time limit in the
  # trusted config counts when set. Read from there and not the environment, so
  # it also holds under GATE1_RUNNER_UID, where sudo drops the caller's variables.
  _ROUTER_LIMIT_RC=0
  _ROUTER_LIMIT="$(ph_value "$_ROUTER_ROOT" timeout_seconds)" || _ROUTER_LIMIT_RC=$?
  if [ "$_ROUTER_LIMIT_RC" -eq 1 ]; then
    _ROUTER_LIMIT="${RUN_PR_TESTS_PROJECT_TIMEOUT:-900}"
  elif [ "$_ROUTER_LIMIT_RC" -ne 0 ]; then
    echo "[run-pr-tests] the project's time limit cannot be used; no test is run" >&2
    exit 1
  fi
fi

# _router_takes <file> <suite the engine gave it> — the router adds coverage, it
# does not replace any: it takes a file no suite claims, or one that was going to
# the project's own test command. Never an engine file, the config or itself.
_router_takes() {
  [ -n "${_ROUTER_CLAIMS[$1]:-}" ] || return 1
  if _is_engine_owned "$1" ||
     ! ph_differs "$_ROUTER_ROOT/$1" "$_ROUTER_ROOT/.autonomous-team/config.json" ||
     ! ph_differs "$_ROUTER_ROOT/$1" "$ROUTER"; then
    return 1
  fi
  case "$2" in
    "" | project-tests) return 0 ;;
    tui) [ ! -f "$REPO_ROOT/tui/package.json" ] ;;
    *) return 1 ;;
  esac
}

# Detect which suites to run
RUN_PYTHON=false
RUN_DASHBOARD=false
RUN_TUI=false
RUN_TS_BACKEND=false
RUN_ORPHAN_TRIAGE=false
RUN_TUI_ANTI_PATTERNS=false
RUN_POST_MERGE_HOOK=false
RUN_PR_PLANE=false
RUN_PR_AMEND_E2E=false

# Parallel to the loop below: which suite (if any) claimed ROUTING_FILES[i].
# Manifest field only (D#2132) — not a routing-logic change. Unmatched
# files stay "" here and are reported as `null` further down.
ROUTING_FILES=()
ROUTING_SUITES=()
# Parallel skip reason, set only for a denylisted tests/*.sh file (D#2132 PR-b).
ROUTING_REASONS=()
RUN_GENERIC_BASH=false
GENERIC_BASH_FILES=()
TARGETED_TESTS=()

while IFS= read -r f; do
  [ -n "$f" ] || continue
  suite=""
  if [ "$PROJECT_GATE_CHANGED" = "true" ]; then
    ROUTING_FILES+=("$f")
    ROUTING_SUITES+=("")
    ROUTING_REASONS+=("")
    continue
  fi
  if [ "$PROJECT_MODE" = "true" ] && ! _is_engine_owned "$f"; then
    if _router_takes "$f" project-tests; then
      ROUTER_FILES+=("$f")
      ROUTING_FILES+=("$f")
      ROUTING_SUITES+=("project-router")
      ROUTING_REASONS+=("")
      continue
    fi
    ROUTING_FILES+=("$f")
    ROUTING_SUITES+=("project-tests")
    ROUTING_REASONS+=("")
    continue
  fi
  case "$f" in
    fx_engine/*|tests/*.py|*_test.py|test_*.py)
      # tests/*.py spans nested dirs too (case globbing lets * cross a slash),
      # so this still catches tests/backend/*.py, tests/integration/*.py,
      # tests/orchestrator/*.py, tests/corpus_drift/*.py etc. Narrowed from
      # tests/* (D#2177): that used to also match tests/*.sh, which is what
      # sent bash suites into the 900s pytest arm on top of their own bash
      # run below — nothing ever cleared RUN_PYTHON for them. Non-Python
      # content under tests/lib/ and tests/fixtures/ falls out of this arm
      # on purpose; it has no suite of its own and is reported suite:null.
      RUN_PYTHON=true; suite="pytest" ;;
    dashboard/*)
      RUN_DASHBOARD=true; suite="dashboard" ;;
    ts-backend/*)
      RUN_TS_BACKEND=true; suite="ts-backend" ;;
    tui/*)
      RUN_TUI=true; suite="tui" ;;
    *.spec.ts|*.test.ts)
      # Only route root-level spec/test files to TUI; ts-backend's are already caught above
      if [[ "$f" != ts-backend/* ]]; then
        RUN_TUI=true
        suite="tui"
      fi
      ;;
    scripts/triage-orphan-diffs.sh|scripts/reap-worktrees.sh|scripts/lib/orphan-triage.sh|scripts/lib/worktree-registry.sh|tests/test_triage_orphan_diffs.sh)
      RUN_ORPHAN_TRIAGE=true; suite="orphan-triage" ;;
    dashboard_tui/*)
      RUN_TUI_ANTI_PATTERNS=true; suite="tui-anti-patterns" ;;
  esac

  # The engine's own Python under hooks/ and scripts/: run the tests that belong
  # to the file. Elsewhere these are a project's files and are routed as before.
  # A project may have its own engine/manifest.json, so two engine files are asked for.
  if [ "$_STAMPED" = false ] && [ -f "$REPO_ROOT/engine/manifest.json" ] &&
     [ -f "$REPO_ROOT/loop-bootstrap/bootstrap.sh" ]; then
    case "$f" in
      hooks/*.py|scripts/*.py)
        if [[ "${f##*/}" == test_*.py || "$f" == *_test.py ]] && [[ "$f" != */fixtures/* ]] &&
           [ -f "$REPO_ROOT/$f" ]; then
          # A changed test file runs itself: the pytest arm does not collect these folders.
          TARGETED_TESTS+=("$f"); suite="pytest-targeted"
        elif [ -z "$suite" ]; then
          _PY=(); _SH=(); _DENIED=""
          _FOUND="$(python3 -I "$SCRIPT_DIR/lib/gate1_tests_for.py" "$REPO_ROOT" "$f")" || _FOUND=""
          while IFS= read -r _t; do
            case "$_t" in
              "") ;;
              *.sh) if _bash_suite_denylist_reason "$_t" >/dev/null; then _DENIED="$_t"; else _SH+=("$_t"); fi ;;
              *) _PY+=("$_t") ;;
            esac
          done <<<"$_FOUND"
          if [ -n "$_DENIED" ]; then
            echo "[run-pr-tests] $f is run by $_DENIED, which is on the denylist: it stays unrouted" >&2
          elif [ $(( ${#_PY[@]} + ${#_SH[@]} )) -eq 0 ]; then
            echo "[run-pr-tests] no test found for $f (none imports, loads or runs it, and there is no test_<name>.py): no test is run for it, so it stays unrouted" >&2
          else
            [ ${#_SH[@]} -eq 0 ] || { RUN_GENERIC_BASH=true; GENERIC_BASH_FILES+=("${_SH[@]}"); suite="bash ${_SH[0]}"; }
            [ ${#_PY[@]} -eq 0 ] || { TARGETED_TESTS+=("${_PY[@]}"); suite="pytest-targeted"; }
          fi
        fi
        ;;
    esac
  fi

  # A second case on purpose. The one above stops at its first matching arm, so
  # anything under tests/ is claimed by the `fx_engine/*|tests/*` arm and can never
  # reach a later one — a suite keyed only there would look registered and never
  # run. Keeping this separate also means touching a test file still triggers
  # pytest, as it did before.
  case "$f" in
    scripts/post-merge-hook.sh|scripts/lib/auto-pull-step.sh|scripts/lib/auto-pull-recover.sh|scripts/lib/own-folder.sh|tests/test_post_merge_hook_pull.sh|tests/test_post_merge_hook_wiring.sh|tests/test_no_heredoc_hook_copies.sh|tests/test_auto_pull_recover.sh|tests/test_post_merge_hook_unmerged_paths.sh|tests/test_post_merge_hook_ac_rate.sh)
      RUN_POST_MERGE_HOOK=true
      [ -z "$suite" ] && suite="post-merge-hook"
      ;;
  esac

  # D#2563: the plane-resolution module and every PR-side caller it touched.
  # Same reasoning as RUN_POST_MERGE_HOOK just above — a source file in this
  # set changing ALONE (no test file in the same diff) used to claim no
  # suite at all and run zero bash tests for it; that's how a broken fixture
  # in tests/test_pr_plane.sh reached a PR with a green-sounding Gate 1
  # number nobody's tooling would have re-run.
  case "$f" in
    scripts/lib/pr-plane.sh|scripts/lib/pr-tree.sh|scripts/merge-and-hook.sh|scripts/post-merge-hook.sh|scripts/lib/auto-pull-step.sh|scripts/spawn-agent.sh|scripts/check-pr-dashboard-touched.sh|tests/test_pr_plane.sh|tests/test_pr_tree_provisioning.sh|tests/test_merge_and_hook.sh|tests/test_post_merge_hook_browser_queue.sh)
      RUN_PR_PLANE=true
      [ -z "$suite" ] && suite="pr-plane"
      ;;
  esac

  # D#2634: the pr_amend fetch route's source files + the e2e suite that
  # exercises it. Same reasoning as RUN_PR_PLANE just above — before this
  # arm, a PR touching only fx_engine/prompt_builder.py, fx_engine/spawn_payload.py,
  # or scripts/spawn-agent.sh never ran tests/test_spawn_agent_pr_amend_e2e.sh
  # unless that suite file was itself in the diff, so a change to the code the
  # suite exists to guard could reach a PR with a green Gate 1 that never
  # exercised it. fx_engine/spawn_templates/*.tmpl is deliberately not in this
  # arm (D#2634 PM decision): no template carries the PR_AMEND_ROUTE block
  # (built in prompt_builder.py), and templates already match fx_engine/* above,
  # so pytest covers them without this arm's help. [ -z "$suite" ] means this
  # never relabels a file the arms above already claimed: prompt_builder.py
  # and spawn_payload.py keep suite="pytest" (set by the fx_engine/* arm), and
  # spawn-agent.sh keeps suite="pr-plane" (set by the arm just above) — this
  # arm only adds the e2e suite to RUN_PR_AMEND_E2E, it never changes a file's
  # routing label.
  case "$f" in
    fx_engine/prompt_builder.py|fx_engine/spawn_payload.py|scripts/spawn-agent.sh|tests/test_spawn_agent_pr_amend_e2e.sh)
      RUN_PR_AMEND_E2E=true
      [ -z "$suite" ] && suite="pr-amend-e2e"
      ;;
  esac

  # A third case, same reasoning as the second: a suite keyed only under
  # tests/ can't be reached by an earlier arm in the first case block. Any
  # directly-changed top-level tests/*.sh file maps to itself, overriding
  # whatever suite label the arms above gave it — this is what makes
  # tests/test_merge_gate.sh (and the two RUN_ORPHAN_TRIAGE arm's shadowed
  # entries) show up as the bash suite that actually tests them instead of
  # a pytest sweep that never collects them (D#2132 PR-b). A denylisted file
  # is reported skipped with a reason instead of queued to run.
  reason="" gone=false
  case "$f" in
    tests/*.sh)
      if [[ "${f#tests/}" != */* ]]; then
        if reason="$(_bash_suite_denylist_reason "$f")"; then
          suite=""
        elif [ ! -e "$REPO_ROOT/$f" ]; then
          # Deleted, or the old name of a renamed test: there is nothing to run,
          # and it still needs its cover like any file no suite claims.
          suite="" gone=true
        else
          suite="bash $f"
          RUN_GENERIC_BASH=true
          GENERIC_BASH_FILES+=("$f")
        fi
      fi
      ;;
  esac

  if [ -z "$reason" ] && [ "$gone" = false ] && _router_takes "$f" "$suite"; then
    ROUTER_FILES+=("$f")
    suite="project-router"
  fi

  ROUTING_FILES+=("$f")
  ROUTING_SUITES+=("$suite")
  ROUTING_REASONS+=("$reason")
done <<< "$CHANGED_FILES"

# When the router took every file that was going to the project's test command,
# that command is not run.
if [ "$PROJECT_MODE" = "true" ] && [ ${#ROUTER_FILES[@]} -gt 0 ] &&
   [[ " ${ROUTING_SUITES[*]} " != *" project-tests "* ]]; then
  PROJECT_MODE=false
fi

# Assemble the routing manifest + the "nothing claims this" stderr line.
# A denylisted file has an empty suite too, but it's not unrouted — it was
# claimed and deliberately skipped, which ROUTING_REASONS records.
ROUTING_JSON=$(python3 -I -c '
import json, sys
# Always split (never guard on "argv is falsy -> []"): by this point in the
# script CHANGED_FILES is non-empty, so there is always >=1 file, and a
# single file with an all-empty field (an unrouted or non-skipped entry)
# makes argv[N] == "" too — the old falsy guard silently produced [] there,
# zip()-truncated every other array to empty, and the whole manifest came
# back "routing":[] (D#2132 PR-b, caught by the routing self-test).
files = sys.argv[1].split("\x1e")
suites = sys.argv[2].split("\x1e")
reasons = sys.argv[3].split("\x1e")
out = []
for f, s, r in zip(files, suites, reasons):
    entry = {"file": f, "suite": (s or None)}
    if r:
        entry["skipped"] = True
        entry["reason"] = r
    out.append(entry)
print(json.dumps(out))
' "$(IFS=$'\x1e'; echo "${ROUTING_FILES[*]:-}")" "$(IFS=$'\x1e'; echo "${ROUTING_SUITES[*]:-}")" "$(IFS=$'\x1e'; echo "${ROUTING_REASONS[*]:-}")")

# Said for the reader: files no suite claims, and (kept in the receipt) files no
# test covers beside tested ones. Names are quoted, because the pull request
# chose them.
NO_TEST_JSON="$(python3 -I -c '
import json, sys
routing = json.loads(sys.argv[1])

def say(what, names):
    quoted = ["\"%s\"" % "".join(c if c.isprintable() and c != "\"" else "?" for c in n) for n in names]
    print("[run-pr-tests] " + what + ": " + " ".join(quoted), file=sys.stderr)

unclaimed = [e["file"] for e in routing if e["suite"] is None and not e.get("skipped")]
if unclaimed:
    say("no suite claims", unclaimed)
kept = {}
none = [e["file"] for e in routing if e["suite"] is None]
if none and len(none) < len(routing):
    say("no test covers", none)
    kept["no_test_covers"] = none
print("".join(",%s:%s" % (json.dumps(k), json.dumps(v)) for k, v in kept.items()))
' "$ROUTING_JSON")"
PROJECT_TESTS_JSON+="$NO_TEST_JSON"

# The changed files that run on this computer after the merge, kept in the receipt.
_GUARD_ROOT="$(source "$SCRIPT_DIR/lib/project-hooks.sh" && ph_root)" || _GUARD_ROOT=""
ALTERS="$(python3 -I "$SCRIPT_DIR/lib/guarded_files.py" \
  "${_GUARD_ROOT:+$_GUARD_ROOT/.autonomous-team/config.json}" <<<"$ROUTING_JSON")" || ALTERS=""
[ -z "$ALTERS" ] || PROJECT_TESTS_JSON+=",\"alters_what_runs\":$ALTERS"

# Accumulate results as JSON array entries
RESULTS=()
AGGREGATE_EXIT=0

# Two settings of the engine's own pytest arms, off unless exactly true. They
# count once they are on the default branch: they are read from that branch's
# commit in the operator's main checkout (as last fetched; its local branch only
# where there is no remote), never from its working files, whatever it is on, or
# from the tree under test: a PR must not widen its own exemptions. A checkout
# that cannot be found, that is the tree under test itself, or whose default
# branch has no config, leaves both off, the stricter run.
#   gates.gate1_skip_engine_python_suites  the arms are not run; each is recorded
#     as skipped with no exit code. The run's own exit code covers what did run;
#     the receipt check refuses a receipt with a skipped test, so it is no pass.
#   gates.gate1_pytest_baseline  a failing tree-wide run is repeated on the merge
#     base with the default branch and fails only on failing ids that are new.
#     Both run in clean copies that also hold the tree's untracked files (not the
#     ignored ones, nor folders with a repository of their own). The copies so
#     have no ignored files (.env, node_modules): a project whose tests need
#     them should not switch this on. No base, a run that did not finish, or a
#     test that passed on the base, did not run on the PR and is still defined
#     there leaves it failed; one the PR removed is listed in the receipt. Ids
#     are compared, not reasons: a test that already failed and now fails for
#     another reason still counts as known.
_SKIP_ENGINE_PYTHON=false
_PYTEST_BASELINE=false
_GATE_HOME="$(unset FX_ENGINE_DIR FX_PROJECT_ROOT FX_LAYOUT; source "$SCRIPT_DIR/lib/project-root.sh" 2>/dev/null && fx_trusted_main_root 2>/dev/null)" || _GATE_HOME=""
if [ -n "$_GATE_HOME" ] &&
   [ "$(readlink -f "$_GATE_HOME")" != "$(readlink -f "$REPO_ROOT")" ]; then
  for _GATE_REF in origin/HEAD origin/main origin/master refs/heads/main refs/heads/master ""; do
    [ -n "$_GATE_REF" ] && git -C "$_GATE_HOME" rev-parse -q --verify "$_GATE_REF^{commit}" >/dev/null 2>&1 && break
  done
  _GATE_SETTINGS="$([ -n "$_GATE_REF" ] && git -C "$_GATE_HOME" show "$_GATE_REF:./.autonomous-team/config.json" 2>/dev/null | python3 -I -c 'import json, sys
try:
    gates = json.load(sys.stdin)["gates"]
    for key in ("gate1_skip_engine_python_suites", "gate1_pytest_baseline"):
        if gates.get(key) is True:
            print(key)
except Exception:
    pass')" || _GATE_SETTINGS=""
  [[ "$_GATE_SETTINGS" != *gate1_skip_engine_python_suites* ]] || _SKIP_ENGINE_PYTHON=true
  [[ "$_GATE_SETTINGS" != *gate1_pytest_baseline* ]] || _PYTEST_BASELINE=true
  # One that is only in the working config.json is said, so it is not a puzzle.
  for _GATE_KEY in gate1_skip_engine_python_suites gate1_pytest_baseline; do
    [[ "$_GATE_SETTINGS" == *"$_GATE_KEY"* ]] ||
      ! grep -Eq "\"$_GATE_KEY\"[[:space:]]*:[[:space:]]*true" "$_GATE_HOME/.autonomous-team/config.json" 2>/dev/null ||
      echo "[run-pr-tests] gates.$_GATE_KEY does not count: it is in config.json here but not on the default branch" >&2
  done
fi

_record_skipped_by_config() { # <command>
  echo "[run-pr-tests] $1 skipped by gates.gate1_skip_engine_python_suites -- recorded as skipped, not as a pass" >&2
  RESULTS+=("{\"command\":$(_json_str "$1"),\"exit_code\":null,\"duration_seconds\":0,\"skipped\":true,\"skip_reason\":\"skipped-by-config: gates.gate1_skip_engine_python_suites\"}")
}

# -x, --maxfail or --lf from the tree's settings or PYTEST_ADDOPTS must not end a
# compared run early; the command line wins. xunit1 records each test's file.
_PYTEST_COMPARED=(--maxfail=0 -o junit_family=xunit1)

# _baseline_clone <commit> <folder>: that commit, with a repository (tests may ask
# git about the tree) and the given tree's untracked files.
_baseline_clone() {
  git clone -q --shared --no-checkout "$REPO_ROOT" "$2" &&
    git -C "$2" -c core.hooksPath=/dev/null checkout -q --detach "$1" &&
    python3 -I "$SCRIPT_DIR/lib/pytest_new_failures.py" --copy-untracked "$REPO_ROOT" "$2"
}

# run_suite's verdict hook for the tree-wide arm: $1 is the run's exit code.
# Sets POST_EXIT and POST_EXTRA_JSON.
_pytest_baseline_post() {
  POST_EXIT="$1"
  [ "$1" = 1 ] || return 0 # green, or a timeout or crash that stays one
  # The base is on the default branch: the tip the caller read, or the fetched
  # one. Never --pr-base-sha, which can name a commit of the PR itself.
  local base_sha="" base_rc=none found="" rc=0 ref="$COMPARE_BASE_ARG" pid
  [ -n "$ref" ] || [ "$NO_PR_BASE" = true ] || ref="origin/HEAD origin/main origin/master"
  for ref in $ref; do
    base_sha="$(git -C "$REPO_ROOT" merge-base "$PR_HEAD_SHA" "$ref" 2>/dev/null)" && break
    base_sha=""
  done
  # Compared with itself, every failure would be a known one.
  if [ "$base_sha" = "$PR_HEAD_SHA" ] || [ "$base_sha" = "$TREE_HEAD_SHA" ]; then
    echo "[run-pr-tests] the merge base is the commit under test itself; nothing to compare with" >&2
    base_sha=""
  fi
  if [ -n "$base_sha" ] && _baseline_clone "$base_sha" "$_BASELINE_DIR/tree"; then
    mkdir -p "$_BASELINE_DIR/state"
    base_rc=0
    echo "[run-pr-tests] running the failing suite again on the merge base $base_sha" >&2
    (cd "$_BASELINE_DIR/tree" && timeout --kill-after=5s "${RUN_PR_TESTS_PYTEST_TIMEOUT:-900}" \
      env -u RUN_SUITE_POST_FN -u RUN_SUITE_TIMEOUT_SECONDS AUTONOMOUS_TEAM_STATE_DIR="$_BASELINE_DIR/state" \
      python3 -m pytest "${TEST_DIRS[@]}" -q "${_PYTEST_COMPARED[@]}" --junitxml="$_BASELINE_DIR/base.xml") >/dev/null 2>&1 &
    pid=$!
    _CURRENT_SUITE_PID="$pid"
    wait "$pid" || base_rc=$?
    _CURRENT_SUITE_PID=""
  else
    echo "[run-pr-tests] no merge base to compare with; the failure stands" >&2
  fi
  found="$(python3 -I "$SCRIPT_DIR/lib/pytest_new_failures.py" "$_BASELINE_DIR/pr.xml" "$_BASELINE_DIR/base.xml" "$base_rc" "$REPO_ROOT" "$base_sha" "$TREE_HEAD_SHA")" || rc=$?
  [ "$rc" -ne 0 ] || [ -z "$found" ] || POST_EXIT=0
  [ -n "$found" ] || found='{"reason":"incomplete"}'
  POST_EXTRA_JSON=",\"baseline\":{\"base_sha\":\"$base_sha\",\"base_exit_code\":\"$base_rc\",\"pytest_exit_code\":1,\"compared\":$found}"
  echo "[run-pr-tests] against the merge base: $found" >&2
}
# Dedup by display command — the generic tests/*.sh rule and the legacy
# RUN_ORPHAN_TRIAGE/RUN_POST_MERGE_HOOK registries below can both claim the
# same bash suite for the same PR; running it twice would double-count it
# in tests_run (D#2132 PR-b).
declare -A _RAN_COMMANDS=()

# Termination trap (D#2177 fix b). An enclosing `timeout` — the shape that
# produced the reviewer-measured "exit=124, 0 bytes" case — sends TERM to
# this script's whole process group when it isn't invoked with --foreground.
# Without this trap, that kill discards RESULTS/ROUTING_JSON (both
# main-shell variables — run_suite appends here directly, not in a
# subshell) along with the process, so a partial success reads as zero
# suites ran: the same shape of silence D#2132 was filed about, reproduced
# at the process-termination layer instead of the routing layer.
#
# An earlier version of this fix added --foreground to run_suite's inner
# `timeout` call so the trap would fire promptly instead of being deferred
# until run_suite's foreground command completed. That broke the bound
# itself: --foreground stops `timeout` from creating a process group for
# the command it monitors, so when that command forks its own child
# (pytest workers, a backgrounded step, etc.) `timeout` can only kill the
# direct child — the grandchild survives, and because run_suite piped
# suite output live into `sed`, that surviving grandchild kept the pipe's
# write end open and the whole script blocked on `sed`'s read() long past
# the suite's own bound (reviewer-measured: RUN_PR_TESTS_PYTEST_TIMEOUT=2
# against a suite forking a 30s child ran the full 30s). Both problems
# traced back to the same thing — a live pipe whose completion depends on
# every writer closing it, including ones outside our control — not to
# --foreground specifically.
#
# Fixed by having run_suite background its command and `wait` on that PID
# instead of running a synchronous foreground pipe: `wait PID` is the one
# bash construct the manual documents as interruptible by a pending trap,
# so the trap fires the instant a signal arrives regardless of what the
# suite's process tree is still doing. Suite output goes to a temp file
# instead of a live pipe, so noticing "the direct child exited" no longer
# depends on a pipe actually draining. `timeout` no longer needs
# --foreground — back to plain `timeout --kill-after`, so it goes back to
# creating its own process group for the suite and can kill that whole
# group (grandchildren included) when its own bound fires, exactly as it
# does on unmodified main. `_CURRENT_SUITE_PID` below is best-effort
# cleanup, not what makes either fix work: on a kill, the trap also reaches
# into that suite's process tree by PID so it doesn't linger as an orphan
# after this script exits.
_MANIFEST_EMITTED=false
LAST_SUITE_EXIT=0
_CURRENT_SUITE_PID=""

# Sends $2 (default TERM) to every descendant of PID $1, deepest first,
# then to $1 itself. Walks the tree by PID rather than assuming any
# particular process-group nesting, so it doesn't matter how many levels
# `timeout` and the suite itself created.
_kill_tree() {
  local pid="$1" sig="${2:-TERM}" child
  for child in $(pgrep -P "$pid" 2>/dev/null); do
    _kill_tree "$child" "$sig"
  done
  kill "-$sig" "$pid" 2>/dev/null || true
}

_emit_partial_manifest() {
  set +e  # must not itself fail and swallow the emission
  [ "$_MANIFEST_EMITTED" = "true" ] && exit 124
  _MANIFEST_EMITTED=true
  [ -n "$_CURRENT_SUITE_PID" ] && _kill_tree "$_CURRENT_SUITE_PID" TERM
  # The compared copies hold the tree's untracked files, which may include keys.
  [ -z "${_BASELINE_DIR:-}" ] || rm -rf "$_BASELINE_DIR"
  local _joined=""
  if [ ${#RESULTS[@]} -gt 0 ]; then
    _joined=$(IFS=,; echo "${RESULTS[*]}")
  fi
  local _partial_json
  _partial_json=$(printf '{"routing":%s,"tests_run":[%s],"partial":true,"measured_tree":%s%s}' "$ROUTING_JSON" "$_joined" "$MEASURED_TREE_JSON" "$PROJECT_TESTS_JSON")
  printf '%s\n' "$_partial_json"
  _emit_manifest_out "$_partial_json"
  exit 124
}
trap _emit_partial_manifest TERM INT

run_suite() {
  local label="$1"; shift
  local cmd_display="$1"; shift
  local cwd="$1"; shift
  [ -n "${_RAN_COMMANDS[$cmd_display]:-}" ] && return 0
  _RAN_COMMANDS["$cmd_display"]=1
  # remaining args are the command to execute
  local T0
  T0=$(date +%s)
  local exit_code=0

  # Ground state before the command runs — a run whose cwd vanishes mid-run
  # (D#1809: a corrupted reviewer run once read as 489 ordinary test
  # failures on a clean branch) must not be able to pass through as either
  # an ordinary pass or an ordinary set of failures.
  local ground_before=1
  wt_ground_intact "$cwd" && ground_before=0

  # Optional per-call bound via RUN_SUITE_TIMEOUT_SECONDS (prefix-assigned by
  # the caller, so scoped to this invocation only). When set, wraps the
  # command in `timeout` and adds a `timed_out` field — a caller-side kill
  # must not look like an ordinary pass or failure either (D#2132).
  local timeout_seconds="${RUN_SUITE_TIMEOUT_SECONDS:-}"
  local outfile
  outfile=$(mktemp)
  # Backgrounded + waited rather than run as a synchronous foreground pipe,
  # and written to a temp file rather than piped live to `sed` (D#2177 —
  # see the trap's comment above for why both of those matter).
  if [ -n "$timeout_seconds" ]; then
    (cd "$cwd" && timeout --kill-after=5s "$timeout_seconds" "$@") >"$outfile" 2>&1 &
  else
    (cd "$cwd" && "$@") >"$outfile" 2>&1 &
  fi
  local suite_pid=$!
  _CURRENT_SUITE_PID="$suite_pid"
  wait "$suite_pid" || exit_code=$?
  LAST_SUITE_EXIT=$exit_code
  _CURRENT_SUITE_PID=""
  sed 's/^/    /' "$outfile" 2>/dev/null
  rm -f "$outfile"

  local ground_after=1
  wt_ground_intact "$cwd" && ground_after=0

  local T1
  T1=$(date +%s)
  local dur=$((T1 - T0))

  # Escape the command string for JSON
  local json_cmd
  json_cmd=$(_json_str "$cmd_display")

  local timed_out_field=""
  if [ -n "$timeout_seconds" ]; then
    if [ "$exit_code" -eq 124 ]; then
      timed_out_field=',"timed_out":true'
    else
      timed_out_field=',"timed_out":false'
    fi
  fi

  # A targeted run says so in the receipt, so nobody reads it as the whole suite.
  [ "$label" != "pytest-targeted" ] || timed_out_field+=',"targeted":true'

  if [ -n "${RUN_SUITE_POST_FN:-}" ]; then
    local POST_EXIT="$exit_code" POST_EXTRA_JSON=""
    "$RUN_SUITE_POST_FN" "$exit_code" || POST_EXIT=1
    exit_code="$POST_EXIT"
    timed_out_field+="$POST_EXTRA_JSON"
  fi

  if [ "$ground_before" -eq 0 ] && [ "$ground_after" -ne 0 ]; then
    RESULTS+=("{\"command\":$json_cmd,\"exit_code\":$exit_code,\"duration_seconds\":$dur,\"ground_lost\":true${timed_out_field}}")
    AGGREGATE_EXIT=1
  else
    RESULTS+=("{\"command\":$json_cmd,\"exit_code\":$exit_code,\"duration_seconds\":$dur${timed_out_field}}")
  fi
  # Best-effort flaky-sentinel record — never blocks the test run. Both
  # streams discarded: `record` prints the appended row to stdout, which
  # otherwise corrupts this script's single-JSON-object manifest whenever
  # any suite actually runs (D#2132).
  # The engine's own copy: an installed project's tree has no fx_engine/ here.
  local flaky="$SCRIPT_DIR/../fx_engine/flaky_sentinel.py"
  [ -f "$flaky" ] || flaky=fx_engine/flaky_sentinel.py  # a copy of the scripts alone
  python3 "$flaky" record --test-id "$cmd_display" --exit-code "$exit_code" \
    >/dev/null 2>&1 || true
  # Best-effort flaky advisory — stderr only, never stdout, so the manifest
  # above stays a single JSON object (D#2132). `advise` itself never prints
  # to stdout; the redirect here is belt-and-suspenders.
  [ ! -f "$flaky" ] || python3 "$flaky" advise --test-id "$cmd_display" >/dev/null || true
  if [ "$exit_code" -ne 0 ]; then
    AGGREGATE_EXIT=$exit_code
  fi
}

# Generic tests/*.sh suites (D#2132 PR-b). Bounded per-suite — an auto-routed
# suite that hangs must be reported timed_out:true, not left to run forever.
if [ "$RUN_GENERIC_BASH" = "true" ]; then
  for gf in "${GENERIC_BASH_FILES[@]}"; do
    RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
      run_suite "$gf" "bash $gf" "$REPO_ROOT" bash "$gf"
  done
fi

# The files the project's router took: its script runs their tests against the
# tree, with the same scratch state dir and empty gh config as project tests.
if [ ${#ROUTER_FILES[@]} -gt 0 ]; then
  _ROUTER_LIST="$(mktemp)"
  printf '%s\n' "${ROUTER_FILES[@]}" >"$_ROUTER_LIST"
  _ROUTER_STATE=$(mktemp -d)
  mkdir -p "$_ROUTER_STATE/gh-empty"
  RUN_SUITE_TIMEOUT_SECONDS="$_ROUTER_LIMIT" \
    run_suite "project-router" "project test router" "$REPO_ROOT" \
    env GATE1_NO_GH=1 GH_CONFIG_DIR="$_ROUTER_STATE/gh-empty" AUTONOMOUS_TEAM_STATE_DIR="$_ROUTER_STATE" \
    bash "$ROUTER" run "$REPO_ROOT" "$_ROUTER_LIST"
  rm -f "$_ROUTER_LIST"
  [ "$AGGREGATE_EXIT" -ne 6 ] || AGGREGATE_EXIT=1
fi

# Customer project's own tests (PROJECT_MODE only). Install first when the
# arm needs one; a failed install fails the run and the test command is not
# attempted against a half-installed tree. Install and test share ONE budget
# (RUN_PR_TESTS_PROJECT_TIMEOUT, default 900s). Keys and tokens are already
# gone (see above), and GH_CONFIG_DIR points at an empty
# dir, so `gh` has no stored credential from the config dir. (GATE1_NO_GH=1 is
# only a marker for the child; a credential in the system keyring is out of
# reach of any env trick here -- only GATE1_RUNNER_UID containment closes that.)
if [ "$PROJECT_MODE" = "true" ]; then
  PROJECT_STATE_DIR=$(mktemp -d)
  _PROJECT_TIMEOUT="${RUN_PR_TESTS_PROJECT_TIMEOUT:-900}"
  _PROJECT_T0=$(date +%s)
  _PROJECT_ENV=(env)
  mkdir -p "$PROJECT_STATE_DIR/gh-empty"
  _PROJECT_ENV+=(GATE1_NO_GH=1 GH_CONFIG_DIR="$PROJECT_STATE_DIR/gh-empty" AUTONOMOUS_TEAM_STATE_DIR="$PROJECT_STATE_DIR")
  _PROJECT_INSTALL_OK=true
  if [ ${#PROJECT_INSTALL_ARGV[@]} -gt 0 ]; then
    RUN_SUITE_TIMEOUT_SECONDS="$_PROJECT_TIMEOUT" \
      run_suite "project-tests:install" "${PROJECT_INSTALL_ARGV[*]}" "$REPO_ROOT" \
      "${_PROJECT_ENV[@]}" "${PROJECT_INSTALL_ARGV[@]}"
    [ "$LAST_SUITE_EXIT" -eq 0 ] || _PROJECT_INSTALL_OK=false
  fi
  if [ "$_PROJECT_INSTALL_OK" = "true" ]; then
    _PROJECT_LEFT=$(( _PROJECT_TIMEOUT - ($(date +%s) - _PROJECT_T0) ))
    [ "$_PROJECT_LEFT" -ge 1 ] || _PROJECT_LEFT=1
    RUN_SUITE_TIMEOUT_SECONDS="$_PROJECT_LEFT" \
      run_suite "project-tests" "${PROJECT_TEST_ARGV[*]}" "$REPO_ROOT" \
      "${_PROJECT_ENV[@]}" "${PROJECT_TEST_ARGV[@]}"
  fi
  # A project runner's own exit 6 must not read as this script's tree-guard refusal.
  [ "$AGGREGATE_EXIT" -ne 6 ] || AGGREGATE_EXIT=1
fi

# Python tests
if [ "$RUN_PYTHON" = "true" ] && [ "$_SKIP_ENGINE_PYTHON" = "true" ]; then
  _record_skipped_by_config "python3 -m pytest (tree-wide)"
elif [ "$RUN_PYTHON" = "true" ]; then
  TEST_DIRS=()
  [ -d "$REPO_ROOT/tests" ] && TEST_DIRS+=("tests/")
  [ -d "$REPO_ROOT/fx_engine/tests" ] && TEST_DIRS+=("fx_engine/tests/")

  if [ ${#TEST_DIRS[@]} -gt 0 ]; then
    # No -x. A runner that stops at the first failure, in a repo whose baseline
    # is not green, can only ever report the baseline — it aborts inside the
    # pre-existing failures and never reaches the PR's own. That makes it
    # structurally incapable of doing the one job it has. Measured at the time
    # this changed: the suite aborted around 4% in, so ~96% of it never ran on
    # any PR. Exit-code aggregation in run_suite is unchanged, so a failure
    # still fails the run — it just says which failures. D#1997 item 10.
    # tests/test_role_surface_parity.py (D#2196) is picked up here by the
    # generic tests/ sweep — no separate registration needed, and it is not
    # on BASH_SUITE_DENYLIST (that list is for tests/*.sh only).
    PYTEST_ARGS="${TEST_DIRS[*]}"
    # Bounded (D#2132: this arm ran unbounded before, 506-514s tree-wide with
    # no timeout at all) and with AUTONOMOUS_TEAM_STATE_DIR exported to a
    # scratch dir — fx_engine/state_paths.py deliberately raises under pytest
    # when that var is unset (see CLAUDE.md's AUTONOMOUS_TEAM_STATE_DIR note).
    PR_TESTS_TIMEOUT_SECONDS="${RUN_PR_TESTS_PYTEST_TIMEOUT:-900}"
    PYTEST_STATE_DIR=$(mktemp -d)
    _POST_FN="" _JUNIT=() _PYTEST_TREE="$REPO_ROOT"
    if [ "$_PYTEST_BASELINE" = "true" ]; then
      _BASELINE_DIR="$(mktemp -d)"
      # The same kind of copy as the base gets, or the two cannot be compared.
      if _baseline_clone "$TREE_HEAD_SHA" "$_BASELINE_DIR/pr-tree"; then
        _PYTEST_TREE="$_BASELINE_DIR/pr-tree"
        _POST_FN=_pytest_baseline_post
        _JUNIT=("${_PYTEST_COMPARED[@]}" --junitxml="$_BASELINE_DIR/pr.xml")
      else
        echo "[run-pr-tests] no clean copy of the tree could be made; nothing is compared and a failure stands" >&2
      fi
    fi
    RUN_SUITE_POST_FN="$_POST_FN" RUN_SUITE_TIMEOUT_SECONDS="$PR_TESTS_TIMEOUT_SECONDS" \
      run_suite "pytest" "python3 -m pytest $PYTEST_ARGS -q" "$_PYTEST_TREE" \
      env -u RUN_SUITE_POST_FN -u RUN_SUITE_TIMEOUT_SECONDS AUTONOMOUS_TEAM_STATE_DIR="$PYTEST_STATE_DIR" python3 -m pytest ${TEST_DIRS[@]} -q ${_JUNIT[@]+"${_JUNIT[@]}"}
    [ -z "${_BASELINE_DIR:-}" ] || rm -rf "$_BASELINE_DIR"
  fi
fi

# The tests that belong to changed files under hooks/ and scripts/: same bound
# and scratch state dir as the pytest arm above.
if [ ${#TARGETED_TESTS[@]} -gt 0 ] && [ "$_SKIP_ENGINE_PYTHON" = "true" ]; then
  _record_skipped_by_config "python3 -m pytest (targeted)"
elif [ ${#TARGETED_TESTS[@]} -gt 0 ]; then
  mapfile -t TARGETED_TESTS < <(printf '%s\n' "${TARGETED_TESTS[@]}" | sort -u)
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_PYTEST_TIMEOUT:-900}" \
    run_suite "pytest-targeted" "python3 -m pytest ${TARGETED_TESTS[*]} -q" "$REPO_ROOT" \
    env AUTONOMOUS_TEAM_STATE_DIR="$(mktemp -d)" python3 -m pytest "${TARGETED_TESTS[@]}" -q
fi

# ts-backend tests (bun test — bounded, never watch mode)
if [ "$RUN_TS_BACKEND" = "true" ] && [ -f "$REPO_ROOT/ts-backend/package.json" ]; then
  # bun is often installed at ~/.bun/bin which isn't on non-interactive CI PATH
  command -v bun >/dev/null 2>&1 || export PATH="$HOME/.bun/bin:$PATH"
  if ! command -v bun >/dev/null 2>&1; then
    echo "[run-pr-tests] ts-backend: bun not found (checked PATH + ~/.bun/bin) — skipping ts-backend tests" >&2
  else
    run_suite "ts-backend:test" "cd ts-backend && bun run test" "$REPO_ROOT/ts-backend" \
      timeout --kill-after=5s 180 bun run test
    run_suite "ts-backend:parity" "bash scripts/ts-backend-parity-check.sh" "$REPO_ROOT" \
      bash scripts/ts-backend-parity-check.sh
  fi
fi

# Dashboard tests (npm test + test:e2e)
if [ "$RUN_DASHBOARD" = "true" ] && [ -f "$REPO_ROOT/dashboard/package.json" ]; then
  # Install deps silently
  (cd "$REPO_ROOT/dashboard" && npm install --silent 2>&1 | tail -3) || true

  # npm run test (unit/vitest) — memory-guardrailed
  # 1. flock /tmp/vitest-host.lock so only one vitest runs per host at a time
  #    (vitest is jsdom + workers; N parallel agents = OOM, observed 2026-05-12)
  # 2. NODE_OPTIONS caps V8 heap at 1.5GB per process (config already pins single fork)
  if (cd "$REPO_ROOT/dashboard" && node -e "const p=require('./package.json');process.exit(p.scripts&&p.scripts.test?0:1)" 2>/dev/null); then
    run_suite "dashboard:test" "flock /tmp/vitest-host.lock npm run test" "$REPO_ROOT/dashboard" \
      env NODE_OPTIONS="--max-old-space-size=1536" \
      flock -w 600 /tmp/vitest-host.lock npm run test -- --reporter=verbose 2>&1 || true
  fi

  # Puppeteer test:e2e disabled 2026-05-11 — Chrome DevTools MCP is the canonical browser test path.
  # The old e2e/run.mjs spawned a fresh headless Chrome per call; with parallel executors this
  # produced 77+ chrome processes. Tracked in D#578 for full archival of dashboard/e2e/.
  echo "[run-pr-tests] dashboard:test:e2e skipped — puppeteer e2e disabled; use MCP scenarios" >&2
fi

# TUI tests
if [ "$RUN_TUI" = "true" ] && [ -f "$REPO_ROOT/tui/package.json" ]; then
  if (cd "$REPO_ROOT/tui" && node -e "const p=require('./package.json');process.exit(p.scripts&&p.scripts.test?0:1)" 2>/dev/null); then
    (cd "$REPO_ROOT/tui" && npm install --silent 2>&1 | tail -3) || true
    run_suite "tui:test" "cd tui && npm run test" "$REPO_ROOT/tui" npm run test
  fi
fi

# Orphan-diff triage tests. When the changed file is the test itself, the
# generic tests/*.sh rule above already ran it (bounded) and _RAN_COMMANDS
# dedup makes these no-ops; they still cover the scripts/*-only-changed case.
if [ "${RUN_ORPHAN_TRIAGE:-false}" = "true" ] && [ -f "$REPO_ROOT/tests/test_triage_orphan_diffs.sh" ]; then
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "triage-orphan-diffs" "bash tests/test_triage_orphan_diffs.sh" "$REPO_ROOT" bash tests/test_triage_orphan_diffs.sh
fi

# Reaper self-exclusion guard — proves the reaper can't delete the worktree
# it's running in (D#1864). D#2159: this suite drove its scenarios through
# the parent_pid/last_heartbeat orphan-detection block, which was archived
# to archive/worktree-registry-heartbeat-half-2026-08-24/ (dead in
# production — nothing calls `worktree_registry register`). The suite went
# with it; see that folder's README for what still covers self-exclusion
# (test_reaper_git_tracked_removal.sh, test_reap_spawn_budget.sh,
# test_sweep_stale_worktrees.sh) and what a replacement would need to cover.
# The file-existence guard below is what makes this a clean no-op rather
# than a silent rot: the suite is gone with a paper trail, not quietly
# skipped in an untracked way.
if [ "${RUN_ORPHAN_TRIAGE:-false}" = "true" ] && [ -f "$REPO_ROOT/tests/test_worktree_self_exclusion.sh" ]; then
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "worktree-self-exclusion" "bash tests/test_worktree_self_exclusion.sh" "$REPO_ROOT" bash tests/test_worktree_self_exclusion.sh
fi

# post-merge-hook auto_pull suites. This registry is the only thing that runs
# them when only a script source file changed: preflight-fast.sh runs pytest
# only and never tests/*.sh, and CI is off repo-wide (D#1937). When the
# changed file is one of the tests themselves, the generic tests/*.sh rule
# above already ran it (bounded) and _RAN_COMMANDS dedup makes the matching
# call here a no-op.
if [ "${RUN_POST_MERGE_HOOK:-false}" = "true" ] && [ -f "$REPO_ROOT/tests/test_post_merge_hook_pull.sh" ]; then
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "post-merge-hook:pull" "bash tests/test_post_merge_hook_pull.sh" \
    "$REPO_ROOT" bash tests/test_post_merge_hook_pull.sh
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "post-merge-hook:wiring" "bash tests/test_post_merge_hook_wiring.sh" \
    "$REPO_ROOT" bash tests/test_post_merge_hook_wiring.sh
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "post-merge-hook:no-heredoc-copies" "bash tests/test_no_heredoc_hook_copies.sh" \
    "$REPO_ROOT" bash tests/test_no_heredoc_hook_copies.sh
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "post-merge-hook:unmerged-paths" "bash tests/test_post_merge_hook_unmerged_paths.sh" \
    "$REPO_ROOT" bash tests/test_post_merge_hook_unmerged_paths.sh
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "auto-pull-recover" "bash tests/test_auto_pull_recover.sh" \
    "$REPO_ROOT" bash tests/test_auto_pull_recover.sh
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "post-merge-hook:ac-rate" "bash tests/test_post_merge_hook_ac_rate.sh" \
    "$REPO_ROOT" bash tests/test_post_merge_hook_ac_rate.sh
fi

# D#2563 plane-resolution suites. Same "only registry that runs them when
# just a script source file changed" role as RUN_POST_MERGE_HOOK above. When
# the changed file is one of the tests themselves, the generic tests/*.sh
# rule already ran it and _RAN_COMMANDS dedup makes the matching call here a
# no-op.
if [ "${RUN_PR_PLANE:-false}" = "true" ] && [ -f "$REPO_ROOT/tests/test_pr_plane.sh" ]; then
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "pr-plane:resolver" "bash tests/test_pr_plane.sh" \
    "$REPO_ROOT" bash tests/test_pr_plane.sh
fi
if [ "${RUN_PR_PLANE:-false}" = "true" ] && [ -f "$REPO_ROOT/tests/test_pr_tree_provisioning.sh" ]; then
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "pr-plane:tree-provisioning" "bash tests/test_pr_tree_provisioning.sh" \
    "$REPO_ROOT" bash tests/test_pr_tree_provisioning.sh
fi
if [ "${RUN_PR_PLANE:-false}" = "true" ] && [ -f "$REPO_ROOT/tests/test_merge_and_hook.sh" ]; then
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "pr-plane:merge-and-hook" "bash tests/test_merge_and_hook.sh" \
    "$REPO_ROOT" bash tests/test_merge_and_hook.sh
fi
if [ "${RUN_PR_PLANE:-false}" = "true" ] && [ -f "$REPO_ROOT/tests/test_post_merge_hook_browser_queue.sh" ]; then
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "pr-plane:post-merge-hook-browser-queue" "bash tests/test_post_merge_hook_browser_queue.sh" \
    "$REPO_ROOT" bash tests/test_post_merge_hook_browser_queue.sh
fi

# D#2634 pr_amend e2e suite. Same "only registry that runs it when just a
# source file changed" role as RUN_PR_PLANE above. When the changed file is
# the suite itself, the generic tests/*.sh rule already ran it (bounded) and
# _RAN_COMMANDS dedup makes the matching call here a no-op. Uses the same
# RUN_PR_TESTS_BASH_TIMEOUT-bounded default as every other bash suite here —
# measured at ~8s real wall-clock on the executor's host (network probe +
# one gh call + one clone + one spawn-agent.sh render), comfortably inside
# the 120s default, so no per-suite override is warranted.
if [ "${RUN_PR_AMEND_E2E:-false}" = "true" ] && [ -f "$REPO_ROOT/tests/test_spawn_agent_pr_amend_e2e.sh" ]; then
  RUN_SUITE_TIMEOUT_SECONDS="${RUN_PR_TESTS_BASH_TIMEOUT:-120}" \
    run_suite "pr-amend-e2e" "bash tests/test_spawn_agent_pr_amend_e2e.sh" \
    "$REPO_ROOT" bash tests/test_spawn_agent_pr_amend_e2e.sh
fi

# TUI anti-pattern pre-merge gate — blocks on error-severity findings
if [ "$RUN_TUI_ANTI_PATTERNS" = "true" ]; then
  echo "[run-pr-tests] dashboard_tui/** touched — running tui-tester pre-merge sweep" >&2
  # The sweep gets this run's own file list: on its own it would read the code
  # repository's pull request of that number, whichever plane this one is on.
  _SWEEP_FILES="$(mktemp)"
  printf '%s\n' "$CHANGED_FILES" >"$_SWEEP_FILES"
  run_suite "tui-anti-patterns" \
    "bash scripts/hooks/pre-merge.d/tui-tester-sweep.sh --pr $PR_NUMBER" \
    "$REPO_ROOT" \
    bash scripts/hooks/pre-merge.d/tui-tester-sweep.sh --pr "$PR_NUMBER" --changed-files "$_SWEEP_FILES"
  rm -f "$_SWEEP_FILES"
fi

# Build JSON output. Disarm the termination trap first — a normal completion
# must never also emit the partial-marked manifest below it (item 6: exactly
# one JSON object on stdout on this path).
trap - TERM INT
_MANIFEST_EMITTED=true
if [ ${#RESULTS[@]} -eq 0 ]; then
  _FINAL_MANIFEST="{\"routing\":$ROUTING_JSON,\"tests_run\":[],\"measured_tree\":$MEASURED_TREE_JSON$PROJECT_TESTS_JSON}"
else
  JOINED=$(IFS=,; echo "${RESULTS[*]}")
  _FINAL_MANIFEST="{\"routing\":$ROUTING_JSON,\"tests_run\":[$JOINED],\"measured_tree\":$MEASURED_TREE_JSON$PROJECT_TESTS_JSON}"
fi
if [ "$PROJECT_GATE_CHANGED" = "true" ]; then
  _FINAL_MANIFEST="${_FINAL_MANIFEST%\}},\"partial\":true}"
  AGGREGATE_EXIT=1
fi
echo "$_FINAL_MANIFEST"
_emit_manifest_out "$_FINAL_MANIFEST"

if [ "$AGGREGATE_EXIT" -ne 0 ] && [ ${#_ENV_REMOVED[@]} -gt 0 ]; then
  echo "[run-pr-tests] These variables were removed before the tests: ${_ENV_REMOVED[*]}. If your tests need one, add its name to tests.keep_env in .autonomous-team/config.json on the base branch. Database addresses, passwords and SSH_AUTH_SOCK are removed on purpose: they can reach a real database or server." >&2
fi
[ -z "$_SUITE_STATE_DIR" ] || rm -rf "$_SUITE_STATE_DIR"

exit $AGGREGATE_EXIT
