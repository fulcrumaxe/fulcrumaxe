#!/usr/bin/env bash
# scripts/start-the-day.sh — morning ritual for Team Lead.
#
# Run this at session start. It:
#   1. Pulls main fresh, restores HEAD if drifted
#   2. Verifies external state dir survived overnight
#   3. Runs morning sweeps (budget, subscription, run-analyst, team_status)
#   4. Prints the day's plan
#
# Output is designed for Team Lead (Claude) to read at session start.
# A human user can also read it for a status snapshot.
#
# Usage:
#   bash scripts/start-the-day.sh
#   bash scripts/start-the-day.sh --no-sweeps  # skip slow checks (run-analyst)
#   bash scripts/start-the-day.sh --muse [--no-sweeps]  # Muse Code: stay on
#     current branch, fetch-only (no HEAD restore, no pull), skip Claude-CLI
#     checks. Main behavior without --muse is unchanged.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The result first. The day runs in a second shell with its output in a file, and
# this one prints what to do next and where the rest is. A day that stops with an
# error is printed whole. FX_START_DAY_FULL=1 prints everything, as it happens.
if [[ "${FX_START_DAY_FULL:-0}" != "1" ]] && _DAY_LOG="$(mktemp "${TMPDIR:-/tmp}/start-the-day.XXXXXX")"; then
  FX_START_DAY_FULL=1 bash "${BASH_SOURCE[0]}" "$@" >"$_DAY_LOG" 2>&1
  _DAY_RC=$?
  if [[ $_DAY_RC -eq 0 ]] && python3 -I "$REPO_ROOT/scripts/lib/morning_report.py" "$_DAY_LOG" "$@"; then
    exit 0
  fi
  cat "$_DAY_LOG"
  exit "$_DAY_RC"
fi
# shellcheck disable=SC1091  # scripts/lib/project-root.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/project-root.sh" || exit 1
PROJECT_ROOT="$(fx_project_root)" || exit 1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# REPO_ROOT is the engine's tree: its code is run from there. OWN_ROOT is the
# project it is installed in, where the day happens. They differ on layout 2.
OWN_ROOT="$(fx_own_project_root)" || exit 1
cd "$OWN_ROOT"
# Seed the engine's lessons into the user's Claude project memory for THIS
# checkout path (adds only what is missing). Covers an install made at a
# temporary path and moved afterwards. Best effort; never blocks the morning.
if [[ -f "$SCRIPT_DIR/seed-memories.sh" && -d "$REPO_ROOT/templates/memory-seed" ]]; then
  # Non-blocking, but a failure is shown: one line with the seeder's last stderr line.
  if ! SEED_ERR="$(bash "$SCRIPT_DIR/seed-memories.sh" --repo "$PROJECT_ROOT" --seeds "$REPO_ROOT/templates/memory-seed" 2>&1 >/dev/null)"; then
    echo "warn: memory seeding skipped: $(printf '%s\n' "$SEED_ERR" | tail -n 1)"
  fi
fi
source "$SCRIPT_DIR/lib/repo-resolve.sh"
# A project that mirrors a public repository must be completely set up for it.
# shellcheck source=scripts/lib/plane-config.sh
source "$SCRIPT_DIR/lib/plane-config.sh"
pc_assert_mirror "$OWN_ROOT" || { echo "start-the-day: refusing to run (see above)." >&2; exit 1; }
REPO="$(_resolve_repo)"
REPO_OWNER="${REPO%%/*}"
REPO_NAME="${REPO##*/}"
# REPO_OWNER/REPO_NAME feed the discussions GraphQL below and belong on the
# Discussion plane. The two `gh pr list` calls do not — they read PRs.
# _require_code_repo prints nothing and returns 1 rather than handing `gh` an
# empty --repo, which gh resolves from the checkout instead of rejecting.
CODE_REPO="$(_require_code_repo "start-the-day")" || exit 1

# Export AUTONOMOUS_TEAM_STATE_DIR from .autonomous-team/project.json's
# state_dir field, if the caller's shell hasn't already set it. Without this,
# every python3 fx_engine/*.py call below (and the EXT default further down)
# falls through to the ~/.autonomous-forever-state/ default regardless of what
# an adopter configured — the exact hardcoded-identity gap this script must
# not have (D#2598).
# shellcheck source=scripts/lib/state-dir.sh
source "$SCRIPT_DIR/lib/state-dir.sh" || exit 1
# A day's start records whose folder this is, if nobody has; resolving it never does.
if [[ -f "$SCRIPT_DIR/../fx_engine/state_owner.py" && -n "${AUTONOMOUS_TEAM_STATE_DIR:-}" ]]; then
  python3 "$SCRIPT_DIR/../fx_engine/state_owner.py" mark "$AUTONOMOUS_TEAM_STATE_DIR" || exit 1
fi

SKIP_SWEEPS=false
MUSE_MODE=false
for arg in "$@"; do
  case "$arg" in
    --no-sweeps) SKIP_SWEEPS=true ;;
    --muse) MUSE_MODE=true ;;
  esac
done

# ── GH_TOKEN: prefer installation token (15k/hr) over user PAT (5k/hr) ───────
# shellcheck source=scripts/lib/gh-token.sh
source "$REPO_ROOT/scripts/lib/gh-token.sh" || true

# ── Auth precondition: fail loudly, once, before any sweep trusts gh ─────────
# D#1787: a `gh` account that can't resolve $REPO doesn't get better on
# retry, and every downstream call silently swallowing its error text turns
# into fabricated numbers. Check once, centrally, right here.
# shellcheck source=scripts/lib/gh-precondition.sh
source "$REPO_ROOT/scripts/lib/gh-precondition.sh"
assert_gh_can_see_repo "$REPO" || exit 1

echo "==============================================================="
echo "Team Lead — Start the Day"
echo "Date: $(date '+%Y-%m-%d %H:%M %Z')"
[[ "$MUSE_MODE" == "true" ]] && echo "Mode: muse (stay on branch, fetch-only, Claude-CLI checks skipped)"
echo "==============================================================="
# Keys in this session's environment: names only, once a day, never a stop.
python3 -I "$REPO_ROOT/scripts/lib/session_keys.py" \
  "${AUTONOMOUS_TEAM_STATE_DIR:-$HOME/.autonomous-forever-state}/session-keys-warned" || true

# ── 0. Loop run-readiness check ──────────────────────────────────────────────
# The 2026-05-15 morning failure: Team Lead read a stale plan and didn't notice
# that /loop hadn't run for >24h. The TUI was showing stale data everywhere
# because no loop iteration had written fresh metric_event / loop-metrics rows.
# The ritual flagged "/health/loop returns error" as a yellow warning but didn't
# explain the consequence or the correct next action.
#
# This section runs FIRST and is loud, because it dictates the next action the
# Team Lead must take. Three signals are checked:
#   1. loop-metrics.jsonl freshness (last canonical /loop iteration)
#   2. metric_event freshness in stats.duckdb (last subsystem-sweep write)
#   3. crontab state (must be disabled — Team Lead is the driver)
echo ""
echo "## 0. Loop run-readiness"
echo ""

LOOP_METRICS_PATH="$PROJECT_ROOT/.autonomous-team/loop-metrics.jsonl"
# Create placeholder if missing so the check always has a file to inspect.
# The file is empty on a fresh install; the first /loop run writes the first row.
if [[ ! -f "$LOOP_METRICS_PATH" ]]; then
  mkdir -p "$(dirname "$LOOP_METRICS_PATH")"
  touch "$LOOP_METRICS_PATH"
  echo "  [info] Created placeholder loop-metrics.jsonl (no /loop iterations yet)"
fi
if [[ -f "$LOOP_METRICS_PATH" ]]; then
  LAST_TS=$(tail -1 "$LOOP_METRICS_PATH" | python3 -c "import sys,json;print(json.loads(sys.stdin.read()).get('timestamp',''))" 2>/dev/null || echo "")
  if [[ -n "$LAST_TS" ]]; then
    AGE_MIN=$(python3 -c "from datetime import datetime,timezone; t=datetime.fromisoformat('$LAST_TS'.replace('Z','+00:00')); print(int((datetime.now(timezone.utc)-t).total_seconds()/60))" 2>/dev/null || echo "?")
    if [[ "$AGE_MIN" == "?" ]]; then
      echo "  ⚠️  loop-metrics.jsonl: could not parse last timestamp"
    elif [[ "$AGE_MIN" -lt 60 ]]; then
      echo "  ✅ Last /loop iteration: ${AGE_MIN}m ago — TUI tiles fresh"
    elif [[ "$AGE_MIN" -lt 180 ]]; then
      echo "  ⚠️  Last /loop iteration: ${AGE_MIN}m ago — TUI tiles getting stale"
      echo "      → Run canonical 8-step /loop now (see memory feedback_canonical_loop_8_steps)"
    else
      echo "  🔴 Last /loop iteration: ${AGE_MIN}m ago — TUI is SHOWING STALE DATA"
      echo "      → Required next action: run canonical 8-step /loop as Team Lead"
      echo "      → Do NOT re-enable cron — Team Lead is the loop driver"
      echo "        (session 85514482 user directive: 'Claude Opus stays Team Lead, cron stays dead')"
    fi
  else
    echo "  ⚠️  loop-metrics.jsonl exists but last line unreadable"
  fi
else
  echo "  🔴 loop-metrics.jsonl missing — no /loop iterations have ever recorded"
  echo "      → Run canonical 8-step /loop as Team Lead to bootstrap"
fi

# metric_event freshness from duckdb
METRIC_AGE=$(python3 -c "
import duckdb
from datetime import datetime, timezone
try:
    db = duckdb.connect('.autonomous-team/stats.duckdb', read_only=True)
    r = db.execute('SELECT MAX(ts) FROM metric_event').fetchone()
    if r[0]:
        age = int((datetime.now(timezone.utc) - r[0].replace(tzinfo=timezone.utc)).total_seconds()/60)
        print(age)
    else:
        print('empty')
except Exception:
    print('error')
" 2>/dev/null)
if [[ "$METRIC_AGE" == "empty" || "$METRIC_AGE" == "error" ]]; then
  echo "  ⚠️  stats.duckdb metric_event: no rows or read error"
elif [[ "$METRIC_AGE" -lt 60 ]]; then
  echo "  ✅ Last metric_event write: ${METRIC_AGE}m ago"
elif [[ "$METRIC_AGE" -lt 180 ]]; then
  echo "  ⚠️  Last metric_event write: ${METRIC_AGE}m ago — KPI tiles getting stale"
else
  echo "  🔴 Last metric_event write: ${METRIC_AGE}m ago — KPI tiles will show stale"
  echo "      → Run canonical /loop step 7.5 (subsystem sweep) to refresh"
fi

# crontab check — must be disabled
# Only lines that name this project: another project's cron is not ours to judge.
CRON_ACTIVE=$(crontab -l 2>/dev/null | grep -vE '^[[:space:]]*#' | grep -F -e "$REPO_ROOT/" -e "$PROJECT_ROOT/scripts/" -e "cd $PROJECT_ROOT " | grep -E "run-loop-iteration|loop-watchdog" | head -1)
if [[ -n "$CRON_ACTIVE" ]]; then
  echo "  🔴 Cron has ACTIVE /loop or watchdog entries — should be disabled"
  echo "      Active line: $CRON_ACTIVE"
  echo "      → Comment out the line: crontab -e   (Team Lead is the loop driver, not cron)"
else
  echo "  ✅ Cron loop entries disabled (correct — Team Lead drives /loop manually)"
fi

# Snapshot refresh timer — this is what keeps the loop snapshot under MAX_AGE.
# It regenerates a read-only status blob; it does not run the loop, which is why
# the cron check above is still correct and still green.
SNAPSHOT_TIMER="$(python3 "$SCRIPT_DIR/../fx_engine/snapshot_timer.py" name).timer"
if systemctl --user is-active --quiet "$SNAPSHOT_TIMER" 2>/dev/null; then
  echo "  ✅ $SNAPSHOT_TIMER active (snapshot stays under 600s)"
else
  echo "  ⚠️  $SNAPSHOT_TIMER not active — the loop snapshot will go stale"
  echo "      → bash \"$SCRIPT_DIR/install-snapshot-timer.sh\""
fi

# Warm the snapshot so the first read of the day is fresh even if the timer's
# next tick is minutes away. This is a warm-up, not the trigger — one call per
# session goes stale ten minutes later, which is the bug this replaced.
if bash "$REPO_ROOT/scripts/refresh-loop-snapshot.sh" >/dev/null 2>&1; then
  echo "  ✅ Loop snapshot refreshed"
else
  echo "  ⚠️  Loop snapshot refresh failed — run bash \"$SCRIPT_DIR/refresh-loop-snapshot.sh\" to see why"
fi

# Reminder of the canonical 8-step loop
echo ""
echo "  ℹ️  How /loop runs: 8 canonical steps, executed by Team Lead"
echo "     in this session (NOT via run-loop-iteration.sh or trigger.py)."
echo "     Steps: 0=preflight, 1=repo, 2=team-log, 3=Discussions, 4=PRs,"
echo "            5=ACT, 6=auto-merge, 7=heartbeat, 7.5=subsystem-sweep,"
echo "            8=now.md update, 9=ScheduleWakeup (skip in interactive sessions)."
echo "     Each step is written out in $REPO_ROOT/scripts/memory-triage/feedback_canonical_loop_8_steps.md"
echo "     The order each piece of work goes through: \"The order of work\" in the Team Lead protocol."

# ── 1. Pull main fresh, restore HEAD if drifted ──────────────────────────────
echo ""
echo "## 1. Sync to fresh main"

# D#1759 (verb) + D#2075 (gate) — two independent defects in what used to be:
#   BRANCH=$(git branch --show-current); [[ != main ]] && symbolic-ref
#   git reset "--mix""ed" origin/main (redirected to swallow output)
#
#   - a "mixed"-mode reset is documented to leave the working directory
#     unchanged; it only moves HEAD/index. So this section reported success
#     while 37
#     tracked files (including hooks/sandbox_rules.py) sat stale on disk for
#     three weeks — HEAD matched origin/main, content did not (D#1759).
#   - the BRANCH != main check is correct in the primary checkout but
#     inverted in a linked worktree, where sitting on worktree-agent-<id> IS
#     the healthy state. It fired precisely when nothing was wrong and
#     repointed a live executor's HEAD onto the shared main ref (D#2075).
#
# Fix: gate on checkout IDENTITY (not branch name) before touching anything,
# then use a verb that actually updates content.
# shellcheck source=scripts/lib/repo-root-resolve.sh
source "$SCRIPT_DIR/lib/repo-root-resolve.sh"

# _resolve_main_repo_root() walks git-common-dir up to the checkout a linked
# working tree was branched from (equal to _resolve_repo_root() outside one).
# Comparing it against the AMBIENT toplevel — not the script's own
# file-anchored idea of its own root — is what actually catches "this shell
# is standing in a worktree", regardless of how the script was invoked. It is
# also immune to AUTONOMOUS_TEAM_REPO_ROOT: that env var only steers where
# _resolve_repo_root() starts looking, but git-common-dir is filesystem truth
# for whatever real path it's handed, so the climb to the true main root
# still happens even if the starting point was spoofed.
_SYNC_MAIN_ROOT="$(_resolve_main_repo_root)"
_SYNC_AMBIENT_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)"
: "${_SYNC_AMBIENT_ROOT:=$OWN_ROOT}"

if [[ "$MUSE_MODE" == "true" ]]; then
  # Muse mode: the operator works on a branch (e.g. `muse`), possibly from a
  # linked worktree. Never restore HEAD and never pull — a pull of
  # origin/main here would merge main into Muse work, and a HEAD restore
  # would yank the operator off their branch. Fetch and report instead.
  _MUSE_BRANCH="$(git -C "$_SYNC_AMBIENT_ROOT" branch --show-current 2>/dev/null || echo detached)"
  echo "  [muse] on '${_MUSE_BRANCH}' — leaving HEAD alone (no restore, no pull)"
  if git -C "$_SYNC_AMBIENT_ROOT" fetch origin main 2>&1 | tail -3; then
    _MUSE_COUNTS="$(git -C "$_SYNC_AMBIENT_ROOT" rev-list --left-right --count HEAD...origin/main 2>/dev/null || echo unknown)"
    echo "  [muse] HEAD vs origin/main (ahead behind): ${_MUSE_COUNTS}"
  else
    echo "  [muse] fetch origin main failed — continuing with local state"
  fi
  echo "  HEAD: $(git -C "$_SYNC_AMBIENT_ROOT" rev-parse --short HEAD) — $(git -C "$_SYNC_AMBIENT_ROOT" log -1 --format=%s)"
else
if [[ "$_SYNC_AMBIENT_ROOT" != "$_SYNC_MAIN_ROOT" ]]; then
  echo "  🔴 REFUSING: this checkout ($_SYNC_AMBIENT_ROOT) looks like a linked"
  echo "     worktree, not the main checkout ($_SYNC_MAIN_ROOT). Syncing here"
  echo "     would move this worktree instead of the main checkout — that's"
  echo "     D#2075, and it already happened to a live executor once."
  echo "     → Run start-the-day.sh from the main checkout instead"
  echo "       ($_SYNC_MAIN_ROOT), or escalate to Team Lead."
  exit 1
fi

# The main checkout is the person's folder: only a fast-forward of the default
# branch happens to it (scripts/lib/own-folder.sh). On a branch of their own,
# say so, leave out the pull and carry on with the day.
# shellcheck source=scripts/lib/own-folder.sh
source "$SCRIPT_DIR/lib/own-folder.sh"
DEFAULT_BRANCH="$(own_folder_default_branch "$_SYNC_MAIN_ROOT")"
_SYNC_PULLED=false

if ! _SYNC_ELSEWHERE="$(own_folder_on_default "$_SYNC_MAIN_ROOT")"; then
  echo "  Not pulled: $_SYNC_ELSEWHERE"
elif _SYNC_EMPTY="$(python3 -I "$SCRIPT_DIR/lib/two_repo_gate.py" empty "$_SYNC_MAIN_ROOT" 2>/dev/null)" &&
  [[ -n "$_SYNC_EMPTY" ]]; then
  # Two repositories, nothing pushed yet: there is nothing to pull.
  echo "  Not pulled: $_SYNC_EMPTY"
elif PULL_OUT="$(own_folder_fast_forward "$_SYNC_MAIN_ROOT")"; then
  _SYNC_PULLED=true
  echo "$PULL_OUT" | tail -8
else
  echo "$PULL_OUT" | tail -10
  echo ""
  echo "  🔴 Could not fast-forward $DEFAULT_BRANCH. Nothing was changed."
  echo "     Files git names above are in the way, or $DEFAULT_BRANCH has"
  echo "     commits of its own. Commit or move aside the files (or push the"
  echo "     commits), then run this script again."
  exit 1
fi
echo "  HEAD: $(git -C "$_SYNC_MAIN_ROOT" rev-parse --short HEAD) — $(git -C "$_SYNC_MAIN_ROOT" log -1 --format=%s)"

# Clear auto-pull-blocked marker if present — start-of-day sync just succeeded
_APB_MARKER="${AUTONOMOUS_TEAM_STATE_DIR:-$HOME/.autonomous-forever-state}/auto-pull-blocked"
if [[ "$_SYNC_PULLED" == true && -f "$_APB_MARKER" ]]; then
  rm -f "$_APB_MARKER"
  echo "  [FIX] Cleared auto-pull-blocked marker (unmerged paths resolved)"
fi
fi # end muse-mode else (main path above unchanged)

# ── 1b. Working-tree vs origin/main content divergence (D#1763) ─────────────
# Runs after the sync block above so origin/main is fresh. This catches what
# HEAD-only checks can't: D#1759 reverted 37 tracked files while HEAD stayed
# exactly at origin/main. A commit-count check reported healthy; only a
# content diff caught it. Deliberately NOT moved earlier — it keys on `git
# diff HEAD`, and a checkout that is merely behind is clean against HEAD, so
# running it before the sync would silently stop catching this cause at all.
echo ""
echo "## 1b. Working-tree divergence check"
if [[ -n "${_SYNC_ELSEWHERE:-}" ]]; then
  # On a branch of one's own, changed files are work, not a broken sync.
  echo "  Left out: the folder is not on $DEFAULT_BRANCH, so changes in it are yours."
else
  DIVERGENCE_JSON=$(python3 "$REPO_ROOT/fx_engine/repo_divergence.py" check --repo-root "$OWN_ROOT")
  DIVERGENCE_RC=$?
  echo "$DIVERGENCE_JSON"
  if [[ $DIVERGENCE_RC -ne 0 ]]; then
    echo ""
    echo "  🔴 ALARM: working tree has diverged from HEAD in a critical path — this is"
    echo "     the D#1759 signature (HEAD correct, tree content wrong). Stopping —"
    echo "     nothing downstream today is trustworthy until this is resolved."
    # The usual cause in an installed project: an update nobody committed yet.
    if ! git -C "$OWN_ROOT" diff --quiet HEAD -- .autonomous-team/engine-install.json 2>/dev/null; then
      echo ""
      echo "  An engine update is waiting to be committed. Commit it, then start again:"
      echo "  Run: $(python3 "$REPO_ROOT/scripts/lib/add_installed.py" --root "$OWN_ROOT" --commit-command)"
    fi
    exit 1
  fi
fi

# Silent unless "plane_mirror" is on; a difference is for the day to sort out.
pc_parity_report "$OWN_ROOT" || true

# ── 2. Verify external state dir intact ──────────────────────────────────────
echo ""
echo "## 2. External state dir health"

EXT=${AUTONOMOUS_TEAM_STATE_DIR:-$HOME/.autonomous-forever-state}
if [[ -d "$EXT" ]]; then
  echo "  ✅ External state dir: $EXT"
  for f in stats.duckdb state.db audit.jsonl circuit-breaker-history.jsonl blackboard; do
    if [[ -e "$EXT/$f" ]]; then
      size=$(du -sh "$EXT/$f" 2>/dev/null | cut -f1)
      echo "    $f: $size"
    else
      echo "    ⚠️  $f: MISSING"
    fi
  done
else
  echo "  ❌ External state dir does not exist!"
  echo "  Run: bash \"$SCRIPT_DIR/setup-state-dir.sh\" (if shipped) or recreate manually"
fi

# Verify .autonomous-team/ symlinks point to external dir. Only where the
# project ships the list of managed paths: a new install keeps no state files
# inside the project, so it has none to link.
if [[ -f ".autonomous-team/state-symlinks.json" ]]; then
echo ""
echo "  Symlinks in .autonomous-team/:"
SYMLINK_COUNT=0
for f in stats.duckdb state.db audit.jsonl circuit-breaker-history.jsonl blackboard; do
  if [[ -L ".autonomous-team/$f" ]]; then
    target=$(readlink ".autonomous-team/$f")
    if [[ "$target" == "$EXT"* ]]; then
      echo "    ✅ $f → $target"
      SYMLINK_COUNT=$((SYMLINK_COUNT + 1))
    else
      echo "    ⚠️  $f → $target (wrong target)"
    fi
  elif [[ -e ".autonomous-team/$f" ]]; then
    echo "    ⚠️  $f exists as REAL file (not symlink) — rerun setup-state-dir.sh"
  else
    echo "    -   $f: not present"
  fi
done

if [[ "$SYMLINK_COUNT" -lt 4 ]]; then
  echo ""
  echo "  ⚠️  Less than 4 symlinks found. Re-establish:"
  echo "      bash \"$SCRIPT_DIR/setup-state-dir.sh\"   # if that script exists"
fi
fi

# ── Self-heal: 8 automated fix-ups before any sweeps ────────────────────────
echo ""
echo "## Self-heal checks"

SELFHEAL_WARNS=()

# 1. State directory — idempotent, creates external dir + symlinks if missing
if bash "$REPO_ROOT/scripts/setup-state-dir.sh" >/dev/null 2>&1; then
  echo "  [OK] State dir"
else
  SELFHEAL_WARNS+=("setup-state-dir failed")
  echo "  [WARN] setup-state-dir failed — runtime state may be missing"
fi

# 2. Sandbox hook — installed AND correct schema (project-local since D#1814)
#
# D#2344: surface the full hook-registration audit (project AND global
# settings, resolved paths, content hashes) instead of running it silently,
# and use it — not a bare `grep -q '"PreToolUse"'` — to decide whether the
# project's sandbox hook needs (re)installing. The old grep only proved the
# string "PreToolUse" appeared somewhere in the project file; it could not
# tell an in-repo registration from a foreign one, and never looked at the
# global settings file at all.
SANDBOX_REINSTALLED=false
echo "  Hook registration audit (D#2344):"
HOOK_AUDIT_OUTPUT=$(bash "$REPO_ROOT/scripts/audit-registered-hooks.sh" 2>&1)
echo "$HOOK_AUDIT_OUTPUT" | sed 's/^/    /'
# B30: the self-heal registers into the gitignored .claude/settings.local.json
# (--local), never the tracked .claude/settings.json. Editing the tracked file
# in the live checkout left an uncommitted change that the next morning's
# divergence check (1b) halts on, and that a later pull can conflict with.
# The audit's "sandbox-hook:" line says whether THIS repo's hooks/sandbox.py is
# registered (script present) for each of Agent, Bash, Edit, Write, NotebookEdit
# and EnterWorktree across the tracked file and the local overlay together. Any
# other in-repo PreToolUse hook does not count.
source "$SCRIPT_DIR/lib/selfheal-dial.sh"
if ! echo "$HOOK_AUDIT_OUTPUT" | grep -q '^sandbox-hook: REGISTERED' &&
  ! selfheal_sandbox_install_ok "$OWN_ROOT/.autonomous-team/config.json" "$REPO_ROOT"; then
  # gates.sandbox_install_asks_dial: the dial is asked before anything is changed.
  SELFHEAL_WARNS+=("sandbox hook not registered; not installed without a yes")
  echo "  [PROPOSE] Sandbox hook missing for some tools or its script is absent: the sandbox is not active, and sandbox.modify does not let this run install it. Apply: bash \"$SCRIPT_DIR/install-sandbox-hook.sh\" --local"
elif ! echo "$HOOK_AUDIT_OUTPUT" | grep -q '^sandbox-hook: REGISTERED'; then
  echo "  [FIX] Sandbox hook missing for some tools or its script is absent — installing into .claude/settings.local.json..."
  if bash "$REPO_ROOT/scripts/install-sandbox-hook.sh" --local >/dev/null 2>&1; then
    SANDBOX_REINSTALLED=true
    # Do not trust the installer's exit code alone: audit again and call it
    # installed only when the audit now says REGISTERED.
    if bash "$REPO_ROOT/scripts/audit-registered-hooks.sh" 2>&1 | grep -q '^sandbox-hook: REGISTERED'; then
      echo "  [OK] Sandbox hook installed"
    else
      SELFHEAL_WARNS+=("sandbox hook still not registered after install")
      echo "  [WARN] Sandbox hook still not registered for every tool after install — sandbox inactive"
    fi
  else
    SELFHEAL_WARNS+=("install-sandbox-hook failed")
    echo "  [WARN] install-sandbox-hook.sh failed — sandbox inactive"
  fi
else
  echo "  [OK] Sandbox hook entry present and resolves in-repo"
fi
# disableAllHooks switches the sandbox off no matter what is registered.
if echo "$HOOK_AUDIT_OUTPUT" | grep -q '\[WARN\] disableAllHooks is true'; then
  echo "  [WARN] disableAllHooks is true in a settings file — all hooks, including the sandbox, are off"
  SELFHEAL_WARNS+=("disableAllHooks is true in a settings file")
fi
# Smoke test: send a block-worthy command; hook must exit 2
SANDBOX_TEST_RESULT=$(echo '{"tool_name":"Bash","tool_input":{"command":"git checkout main"},"cwd":"/tmp/wt-fake"}' \
  | python3 "$REPO_ROOT/hooks/sandbox.py" 2>/dev/null; echo $?)
if [ "$SANDBOX_TEST_RESULT" -eq 2 ]; then
  echo "  [OK] Sandbox blocks correctly"
else
  echo "  [WARN] Sandbox not blocking git-checkout — re-run: bash \"$SCRIPT_DIR/install-sandbox-hook.sh\""
  SELFHEAL_WARNS+=("sandbox smoke test failed (exit=$SANDBOX_TEST_RESULT)")
fi

# 3. Expected gate values — report only (B30). The old fix-up flipped these in
# .autonomous-team/config.json, a tracked file, leaving an uncommitted edit in
# the live checkout (the Team Lead editing its own config). Config the checkout
# tracks is owned by the engine install/update (or an explicit, committed
# change), so nothing here rewrites it. A gate that is not true is YELLOW only
# when it is neither the control_plane default nor a plain committed false
# (an unreadable or non-boolean value); default-off and committed-false gates
# are an info line, since they are deliberate.
GATE_REPORT=$(python3 - "$REPO_ROOT/fx_engine" <<'PYEOF' 2>/dev/null
import json, sys
sys.path.insert(0, sys.argv[1])
import control_plane as cp
c = cp.ControlPlane()
# load() swallows a bad config.json and returns defaults; look at the file
# first so a corrupt one is reported instead of read as "all defaults".
try:
    if c._path.exists():
        json.loads(c._path.read_text(encoding="utf-8"))
except (OSError, ValueError) as e:
    print("CONFIGBAD", "-", "config.json is not valid JSON")
c.load()
for g in ("phased_orchestration", "phased_code_review", "live_run_analyst", "release_manager", "docs_writer"):
    v = c._data.get("gates", {}).get(g)
    d = cp._DEFAULT_GATES.get(g)
    if v is True:
        continue
    if v is None and d is None:
        print("INFO", g, "not set, no default")
    elif v is False and d is False:
        print("INFO", g, "default off")
    elif v is False:
        print("INFO", g, "committed false")
    else:
        print("WARN", g, repr(v))
print("END")
PYEOF
)
GATE_RC=$?
if [ "$GATE_RC" -ne 0 ] || ! printf '%s\n' "$GATE_REPORT" | grep -qx 'END'; then
  echo "  [WARN] gate reader failed (exit $GATE_RC, no END marker) — gate values not checked"
  SELFHEAL_WARNS+=("gate reader failed — gate values not checked")
else
  GATE_LINES=$(printf '%s\n' "$GATE_REPORT" | grep -vx 'END' || true)
  if [ -z "$GATE_LINES" ]; then
    echo "  [OK] Gate values correct"
  else
    while IFS=' ' read -r _kind _gate _why; do
      if [ "$_kind" = "INFO" ]; then
        echo "  [INFO] gates.$_gate is off ($_why) — not edited here"
      elif [ "$_kind" = "CONFIGBAD" ]; then
        echo "  [WARN] .autonomous-team/config.json is not valid JSON — defaults are being used; fix it in a committed change"
        SELFHEAL_WARNS+=("config.json is not valid JSON")
      else
        echo "  [ASK] gates.$_gate has unexpected value $_why — not edited here; fix in a committed change to .autonomous-team/config.json or via the engine install/update"
        SELFHEAL_WARNS+=("gates.$_gate has unexpected value $_why (needs a committed config change)")
      fi
    done <<< "$GATE_LINES"
  fi
fi

# 4. Dashboard ports — start if any are unbound (one call starts all four).
# dashboard/ (the Vite frontend + SSE bridge) is not part of BOOTSTRAP_PATHS
# (loop-bootstrap/bootstrap.sh only ships fx_engine/, scripts/, hooks/ and the
# agent/command role files) — it never lands in a freshly-bootstrapped
# adopter project. Detect that up front and skip with a message rather than
# backgrounding a start-dashboard.sh run that can only fail there.
if [[ ! -f "$REPO_ROOT/dashboard/server.py" ]]; then
  echo "  [SKIP] dashboard not installed in this project (no dashboard/server.py) — dashboard ports left unbound"
else
  # shellcheck source=scripts/lib/dashboard-ports.sh
  source "$SCRIPT_DIR/lib/dashboard-ports.sh"
  resolve_dashboard_ports "$OWN_ROOT"
  PORTS_DOWN=()
  for port in "$VITE_PORT" "$API_PORT" "$RPC_PORT" "$SSE_PORT"; do
    if ! ss -tlnp 2>/dev/null | grep -q ":$port "; then
      PORTS_DOWN+=("$port")
    fi
  done
  if [ "${#PORTS_DOWN[@]}" -gt 0 ]; then
    echo "  [FIX] Dashboard ports not bound (${PORTS_DOWN[*]}) — starting dashboard in background..."
    bash "$REPO_ROOT/scripts/start-dashboard.sh" >/dev/null 2>&1 &
    sleep 5
    STILL_DOWN=()
    for port in "${PORTS_DOWN[@]}"; do
      if ! ss -tlnp 2>/dev/null | grep -q ":$port "; then
        STILL_DOWN+=("$port")
      fi
    done
    if [ "${#STILL_DOWN[@]}" -gt 0 ]; then
      SELFHEAL_WARNS+=("dashboard ports still unbound after start: ${STILL_DOWN[*]}")
      echo "  [WARN] Dashboard ports still unbound: ${STILL_DOWN[*]}"
    else
      echo "  [OK] Dashboard started"
    fi
  else
    echo "  [OK] Dashboard ports bound"
  fi
fi

# 5. chrome-devtools MCP — optional visual-verification tool. Not configuring
# it is a normal, common state (nothing in bootstrap installs it), so an
# absent entry is a skip, not a warning; a present-but-misconfigured entry is
# still a warning worth fixing.
# (Claude CLI only — skipped in muse mode, which has no `claude` CLI)
if [[ "$MUSE_MODE" == "true" ]]; then
  echo "  [muse] browser-tooling check skipped (no Claude CLI here)"
elif claude mcp list 2>/dev/null | grep -q "chrome-devtools"; then
  if claude mcp list 2>/dev/null | grep "chrome-devtools" | grep -q "\-\-headless"; then
    echo "  [OK] chrome-devtools MCP has --headless"
  else
    echo "  [WARN] chrome-devtools MCP missing --headless flag"
    echo "         Fix: claude mcp remove chrome-devtools -s local && claude mcp add -s local chrome-devtools -- npx -y chrome-devtools-mcp@1.17.0 --headless --isolated --no-usage-statistics --no-performance-crux"
    SELFHEAL_WARNS+=("chrome-devtools MCP missing --headless")
  fi
else
  BROWSER_RC=0
  python3 -I "$SCRIPT_DIR/lib/browser_check.py" missing "$PROJECT_ROOT" || BROWSER_RC=$?
  if [[ "$BROWSER_RC" -eq 3 ]]; then
    SELFHEAL_WARNS+=("browser checks are on but chrome-devtools is missing")
  else
    echo "  [SKIP] chrome-devtools MCP not configured (optional — needed only for browser-based visual verification)"
    echo "         To enable: python3 -I $SCRIPT_DIR/lib/browser_check.py on $PROJECT_ROOT"
  fi
fi

# 6. Reap stale polling shells aged >30min (until...sleep patterns)
# etime format from ps: [[DD-]HH:]MM:SS or HH:MM:SS — match minutes ≥ 30 or any hours/days
# Only shells started inside this project: another project waits the same way.
# shellcheck source=scripts/lib/own-process.sh
source "$SCRIPT_DIR/lib/own-process.sh"
REAPED_PIDS=()
while IFS= read -r line; do
  pid=$(echo "$line" | awk '{print $1}')
  if [ -n "$pid" ] && [ "$pid" != "$$" ] && fx_process_is_ours "$pid"; then
    kill "$pid" 2>/dev/null && REAPED_PIDS+=("$pid") || true
  fi
done < <(ps -eo pid,etime,command 2>/dev/null \
  | grep -E 'until[[:space:]]|sleep[[:space:]].*until' \
  | awk '
    {
      etime = $2
      # match: DD-HH:MM:SS or HH:MM:SS or MM:SS where MM>=30
      if (etime ~ /^[0-9]+-/)          { print $1 }  # days prefix = definitely old
      else if (etime ~ /^[0-9]+:[0-9]+:[0-9]+$/) { print $1 }  # HH:MM:SS = old
      else if (etime ~ /^[0-9]+:[0-9]+$/) {
        split(etime, parts, ":")
        if (parts[1]+0 >= 30) { print $1 }  # MM >= 30
      }
    }' \
  | grep -v "^$$\$" 2>/dev/null || true)
if [ "${#REAPED_PIDS[@]}" -gt 0 ]; then
  echo "  [FIX] Reaped ${#REAPED_PIDS[@]} stale polling shell(s): ${REAPED_PIDS[*]}"
else
  echo "  [OK] No stale polling shells"
fi

# 7. /health/loop smoke test (only if port 18099 is bound)
if ss -tlnp 2>/dev/null | grep -q ":18099 "; then
  health=$(curl -sf http://127.0.0.1:18099/health/loop 2>/dev/null || echo "")
  if [ -z "$health" ]; then
    echo "  [WARN] /health/loop returned empty — loop timeline may be stale"
    SELFHEAL_WARNS+=("/health/loop returned empty")
  elif echo "$health" | python3 -c "import json,sys; d=json.load(sys.stdin); exit(0 if d.get('status') not in ('error',None) else 1)" 2>/dev/null; then
    echo "  [OK] /health/loop healthy"
  else
    echo "  [WARN] /health/loop returns error status — check loop-metrics.jsonl freshness"
    SELFHEAL_WARNS+=("/health/loop returns error")
  fi
else
  echo "  [SKIP] /health/loop smoke test (port 18099 not bound)"
fi

# 8. Reap zombie puppeteer Chrome processes from overnight test runs
bash "$REPO_ROOT/scripts/reap-zombie-chromes.sh" 2>/dev/null \
  && echo "  [OK] Puppeteer chrome reaper ran" \
  || echo "  [WARN] Puppeteer chrome reaper failed (non-fatal)"

# 9. Sweep hook-events/ to prevent monotonic growth
SWEEP_OUT=$(bash "$REPO_ROOT/scripts/sweep-hook-events.sh" 2>&1) && SWEEP_OK=true || SWEEP_OK=false
if [[ "$SWEEP_OK" == "true" ]]; then
  LOCKS_DEL=$(echo "$SWEEP_OUT" | grep "stale locks deleted" | grep -oE '[0-9]+' | tail -1 || echo "0")
  ORPHANS_DEL=$(echo "$SWEEP_OUT" | grep "orphan markers removed" | grep -oE '[0-9]+' | tail -1 || echo "0")
  DONE_DEL=$(echo "$SWEEP_OUT" | grep "done/ entries removed" | grep -oE '[0-9]+' | tail -1 || echo "0")
  GZ_CNT=$(echo "$SWEEP_OUT" | grep "blocks files gzipped" | grep -oE '[0-9]+' | tail -1 || echo "0")
  echo "  [OK] hook-events sweep: -${LOCKS_DEL} locks, -${ORPHANS_DEL} orphans, -${DONE_DEL} done entries, ${GZ_CNT} blocks gzipped"
else
  echo "  [WARN] hook-events sweep failed (non-fatal)"
  SELFHEAL_WARNS+=("hook-events sweep failed")
fi

# 9b. Sweep stale git worktrees to prevent the claim-gate false-positive
# incident from reaccumulating (D#1616). Dry-run here by design — bulk
# removal of accumulated worktrees is a deliberate Team Lead action, not
# something that silently happens on every morning ritual.
STALE_WT_OUT=$(bash "$REPO_ROOT/scripts/sweep-stale-worktrees.sh" --dry-run 2>&1) && STALE_WT_OK=true || STALE_WT_OK=false
if [[ "$STALE_WT_OK" == "true" ]]; then
  STALE_WT_COUNT=$(echo "$STALE_WT_OUT" | grep -oE '^-[0-9]+ stale worktrees removed' | grep -oE '[0-9]+' || echo "0")
  echo "  [OK] stale-worktree sweep (dry-run): -${STALE_WT_COUNT} candidate(s) — run 'bash \"$SCRIPT_DIR/sweep-stale-worktrees.sh\" --apply' to actually remove"
else
  echo "  [WARN] stale-worktree sweep failed (non-fatal)"
  SELFHEAL_WARNS+=("stale-worktree sweep failed")
fi

# The engine removes only worktrees it recorded creating, so say how much is
# lying there; a full disk should not be how the person finds out.
_WT_COUNT=0
for _wt in "$_SYNC_MAIN_ROOT/.claude/worktrees"/*/; do
  [[ -d "$_wt" ]] && _WT_COUNT=$((_WT_COUNT + 1))
done
if [[ "$_WT_COUNT" -gt 0 ]]; then
  _WT_SIZE=$(timeout 30 du -sh "$_SYNC_MAIN_ROOT/.claude/worktrees" 2>/dev/null | cut -f1) || _WT_SIZE=""
  echo "  [INFO] ${_WT_COUNT} folder(s) under .claude/worktrees, ${_WT_SIZE:-size not measured} together. To remove one yourself: git worktree remove <path>  (without --force, git refuses if something would be lost)"
fi

# 9c. Report orphaned pytest processes (D#2006). A bare `timeout N` (missing
# --kill-after) can leave a pytest run alive for hours after the agent that
# started it has exited — three such orphans ran 4.6-5.6 hours before
# anyone noticed, burning host contention that other agents correctly
# attributed to "the host is busy" without ever finding the cause. Dry-run
# only, same convention as 9b: this reports, it never signals — reaping is
# a deliberate `--kill` invocation.
ORPHAN_PYTEST_OUT=$(bash "$REPO_ROOT/scripts/process-watchdog.sh" 2>&1) && ORPHAN_PYTEST_OK=true || ORPHAN_PYTEST_OK=false
if [[ "$ORPHAN_PYTEST_OK" == "true" ]]; then
  ORPHAN_PYTEST_COUNT=$(echo "$ORPHAN_PYTEST_OUT" | grep -c "orphaned pytest) —" || true)
  ORPHAN_PYTEST_COUNT="${ORPHAN_PYTEST_COUNT:-0}"
  if [ "$ORPHAN_PYTEST_COUNT" -eq 0 ]; then
    echo "  [OK] No orphaned pytest processes"
  else
    echo "  [WARN] ${ORPHAN_PYTEST_COUNT} orphaned pytest process(es) found — run 'bash \"$SCRIPT_DIR/process-watchdog.sh\" --kill' to reap"
    SELFHEAL_WARNS+=("${ORPHAN_PYTEST_COUNT} orphaned pytest process(es) found")
  fi
else
  echo "  [WARN] orphaned-pytest sweep failed (non-fatal)"
  SELFHEAL_WARNS+=("orphaned-pytest sweep failed")
fi

# 10. Summary: green / yellow / red
echo ""
if [ "${#SELFHEAL_WARNS[@]}" -eq 0 ]; then
  echo "  Status: GREEN — all self-heal checks passed, no manual intervention needed"
else
  echo "  Status: YELLOW — ${#SELFHEAL_WARNS[@]} issue(s) need attention:"
  for w in "${SELFHEAL_WARNS[@]}"; do
    echo "    - $w"
  done
fi

# Discussion text an agent wrote and nothing has posted yet. Named here even with
# --no-sweeps, so a new Discussion or a Spec is not lost in a worktree.
echo ""
echo "## Unposted Discussion text"
python3 "$REPO_ROOT/scripts/publish-discussions.py" list | sed 's/^/  /' \
  || echo "  warn: could not list the outboxes (see the error above)"

# ── 3. Morning sweeps ────────────────────────────────────────────────────────
echo ""
echo "## 3. Morning sweeps"

if [[ "$SKIP_SWEEPS" == "true" ]]; then
  echo "  (skipped via --no-sweeps)"
else
  echo ""
  echo "  Budget:"
  python3 "$REPO_ROOT/fx_engine/budget.py" status 2>/dev/null \
    | python3 -c "import json,sys; d=json.load(sys.stdin); print(f'    spent: {d.get(\"spent\")} / {d.get(\"ceiling\")} ({len(d.get(\"agents\",[]))} agents)')" \
    2>/dev/null || echo "    (budget.py failed)"

  echo ""
  echo "  Subscription:"
  python3 "$REPO_ROOT/fx_engine/subscription_usage.py" 2>/dev/null | sed 's/^/    /' || echo "    (subscription_usage.py failed)"
  python3 "$REPO_ROOT/fx_engine/subscription_usage.py" --weekly 2>/dev/null | head -4 | sed 's/^/    /' || true

  echo ""
  echo "  Self-observe gate:"
  echo -n "    "; python3 "$REPO_ROOT/fx_engine/control_plane.py" get gates.self_observe_enforcement 2>/dev/null || echo "(unset)"

  echo ""
  echo "  Path A gates:"
  echo -n "    phased_orchestration: "; python3 "$REPO_ROOT/fx_engine/control_plane.py" get gates.phased_orchestration 2>/dev/null || echo "(unset)"
  echo -n "    phased_code_review: "; python3 "$REPO_ROOT/fx_engine/control_plane.py" get gates.phased_code_review 2>/dev/null || echo "(unset)"

  # D#2271: CI-gate-decline streak — merges since the last verified CI pass.
  # Silent when 0 (nothing to say); fx_engine/gate_streak.py owns the logic.
  GATE_STREAK_LINE=$(python3 "$REPO_ROOT/fx_engine/gate_streak.py" --render 2>/dev/null || true)
  if [ -n "$GATE_STREAK_LINE" ]; then
    echo ""
    echo "$GATE_STREAK_LINE"
  fi

  echo ""
  echo "  Open PRs:"
  # Check gh's own exit code directly (not the exit code of a pipeline whose
  # last stage is something that always succeeds) so a failed call reports
  # its actual error text instead of a guessed cause.
  PR_LIST_RAW=$(gh pr list --repo "$CODE_REPO" --state open --json number,title,labels --limit 20 2>&1)
  PR_LIST_RC=$?
  if [[ $PR_LIST_RC -ne 0 ]]; then
    echo "    (gh pr list failed, exit ${PR_LIST_RC}: ${PR_LIST_RAW:0:200})"
  else
    printf '%s' "$PR_LIST_RAW" | python3 -c "
import json, sys
try:
    prs = json.load(sys.stdin)
    if not prs:
        print('    (none)')
    for p in prs:
        labels = [l['name'] for l in p.get('labels',[])]
        flags = ' '.join([f'[{l[:18]}]' for l in labels if 'review' in l or 'needs' in l])
        print(f'    #{p[\"number\"]}: {p[\"title\"][:70]} {flags}')
except Exception as e:
    print(f'    (error: {e})')
"
  fi

  echo ""
  echo "  Recent run-analyst findings (last 12h):"
  source "$SCRIPT_DIR/lib/run-analyst-sweep.sh"
  run_analyst_sweep

  echo ""
  echo "  Stats freshness:"
  python3 -c "
import duckdb
try:
    conn = duckdb.connect('.autonomous-team/stats.duckdb', read_only=True)
    r = conn.execute('SELECT COUNT(DISTINCT metric), MAX(ts) FROM metric_event').fetchone()
    print(f'    {r[0]} unique metrics, latest write: {r[1]}')
except duckdb.CatalogException:
    # A new install: the file is there before anything has written a metric.
    print('    (no metrics recorded yet)')
except Exception as e:
    print(f'    (duckdb read failed: {e})')
" 2>/dev/null

  echo ""
  echo "  SPEC_READY Discussions (count):"
  # Same shared parse as the loop selector — a `contains("STATUS:SPEC_READY")`
  # jq filter counted prose mentions as ready and could not see a BLOCKED-BY at
  # all, so the morning count disagreed with what the loop would actually spawn.
  #
  # hasDiscussionsEnabled rides along on the same query (zero extra round
  # trips) because a repo with Discussions turned off returns the exact same
  # shape as a genuinely empty queue — {"nodes":[]}, no GraphQL error — so
  # "0 SPEC_READY" used to read identically for "nothing's ready yet" and
  # "Discussions was never enabled" (D#2217). Distinguish them explicitly
  # instead of reporting a disabled feature as an empty queue.
  gh api graphql -f query='query { repository(owner:"'"$REPO_OWNER"'", name:"'"$REPO_NAME"'") { hasDiscussionsEnabled discussions(first:50, states:OPEN) { nodes { number title body } } } }' 2>/dev/null \
    | python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
from fx_engine.blocked_by import partition_spec_ready
data = json.load(sys.stdin)
repo = data.get("data", {}).get("repository") or {}
if repo.get("hasDiscussionsEnabled") is False:
    print("    ⚠️  GitHub Discussions is DISABLED for this repo — that, not an empty queue, is why this reads 0.")
    print("        Enable it: gh api -X PATCH repos/'"$REPO_OWNER"'/'"$REPO_NAME"' -F has_discussions=true")
else:
    nodes = repo.get("discussions", {}).get("nodes", [])
    ready, blocked = partition_spec_ready(nodes)
    print(f"    {len(ready)} SPEC_READY (spawnable)")
    for num, reasons in blocked:
        print(f"    D#{num} SPEC_READY but BLOCKED — {reasons}")
' "$REPO_ROOT" 2>/dev/null || echo "    (graphql failed)"

  echo ""
  echo "  Dial State:"
  python3 -c "
import sys
sys.path.insert(0, '${REPO_ROOT}')
_VERB_LABELS = {1: 'ask', 2: 'propose-confirm', 3: 'propose-timeout', 4: 'announce', 5: 'act'}
try:
    from fx_engine.dial_registry import list_directives
    from datetime import datetime, timezone
    directives = list_directives()
    for d in directives:
        cls = d['class']
        lvl = d['level']
        ceil = d['ceiling']
        verb = _VERB_LABELS.get(lvl, str(lvl))
        active_timed = []
        for directive in d.get('directives', []):
            ttl = directive.get('ttl_until')
            if ttl:
                try:
                    exp = datetime.fromisoformat(ttl)
                    if exp.tzinfo is None:
                        exp = exp.replace(tzinfo=timezone.utc)
                    if datetime.now(timezone.utc) < exp:
                        revert_ts = exp.strftime('%Y-%m-%dT%H:%MZ')
                        active_timed.append(revert_ts)
                except Exception:
                    pass
        timed_str = ''
        if active_timed:
            timed_str = ' [reverts at ' + ', '.join(active_timed) + ']'
        print(f'    {cls:<25} {verb} (level {lvl}/{ceil}){timed_str}')
except Exception as e:
    print(f'    (dial_registry unavailable: {e})')
" 2>/dev/null || echo "    (dial_registry unavailable)"

  # The two checks below ask whether this repository's own engine files are
  # behind its code plane. An engine installed in its own folder is not part of
  # the project's code; update-check.sh is what answers for it.
  if [[ "$REPO_ROOT" == "$OWN_ROOT" ]]; then
  echo ""
  echo "  Shared-lib staleness (scripts/lib vs code plane, advisory-only, D#2534):"
  bash "$REPO_ROOT/scripts/check-shared-lib-staleness.sh" scripts/lib 2>&1 | sed 's/^/    /' || true

  echo ""
  echo "  Registered-hook staleness (settings-registered hooks/ vs code plane, advisory-only, D#2362):"
  # hook-staleness-check.sh bounds its own gh api calls, but wrap the whole
  # call too: a hang before that script's own timeouts land would otherwise
  # stall the morning sweep the same way the unguarded calls inside it did.
  timeout --kill-after=5s 180 bash "$REPO_ROOT/scripts/hook-staleness-check.sh" 2>&1 | sed 's/^/    /' || true
  else
  echo ""
  echo "  Engine version: not checked (update-check.sh does not work on this layout yet)"
  fi
fi

# ── Time to merge, as GitHub says it ─────────────────────────────────────────
# Also adds pull requests merged without the post-merge hook. Never blocks.
MERGE_RC=0  # pipefail is on: the pipeline's status is the repair's
timeout --kill-after=5s 120 python3 "$REPO_ROOT/fx_engine/stats_merge_times.py" 2>&1 | sed 's/^/  /' || MERGE_RC=$?
if [[ $MERGE_RC -eq 124 || $MERGE_RC -eq 137 ]]; then
  echo "  merge times: stopped at the 120 s limit; the next start of day tries again"
fi

# ── Auto-generate today's plan if absent ─────────────────────────────────────
TODAY=$(date '+%Y-%m-%d')
PLAN_TODAY=".autonomous-team/PLAN-${TODAY}.md"
[ -f "$PLAN_TODAY" ] || bash "$REPO_ROOT/scripts/auto-plan.sh" --date "$TODAY" 2>&1 | sed 's/^/  /'
# Engine bridge: today's plan and the roadmap as a closed-shape snapshot. Never blocks the ritual.
# A failure here used to vanish (>/dev/null || true), so an install missing schemas/
# emitted nothing for weeks. Report it RED; still never stop the ritual.
SNAP_ERR="$(timeout 10 python3 "$REPO_ROOT/scripts/engine-plan-snapshot.py" --root "$OWN_ROOT" --plan-date "$TODAY" 2>&1 >/dev/null)" && SNAP_RC=0 || SNAP_RC=$?
if [[ "$SNAP_RC" -ne 0 ]]; then
  echo "  🔴 Engine event emit failed (exit $SNAP_RC) — engine-events.jsonl is not being written"
  printf '%s\n' "$SNAP_ERR" | tail -n 2 | cut -c1-200 | sed 's/^/      /'
  echo "      → Check that schemas/engine-events.v1.json is installed next to scripts/ (re-run bootstrap)"
fi

# ── 4. The day's plan ────────────────────────────────────────────────────────
echo ""
echo "## 4. Today's Plan"
echo ""

# Find the most recent PLAN-YYYY-MM-DD.md

# Fall back to latest plan if today's doesn't exist
if [[ -f "$PLAN_TODAY" ]]; then
  PLAN_FILE="$PLAN_TODAY"
else
  PLAN_FILE=$(ls -t .autonomous-team/PLAN-*.md 2>/dev/null | head -1)
fi

if [[ -n "$PLAN_FILE" && -f "$PLAN_FILE" ]]; then
  echo "  Plan: $PLAN_FILE"
  echo ""
  cat "$PLAN_FILE"
else
  echo "  ⚠️  No PLAN-*.md file found in .autonomous-team/"
  echo "  Team Lead should generate one for today before acting."
fi

# ── 5. Plan staleness check ──────────────────────────────────────────────────
# Catches the 2026-05-15 failure mode: an end-of-day plan listed D#854 sub-items
# as "remaining" when all 9 had merged the evening before. Operator spawned
# 4 duplicate executors based on the stale plan. See memory
# feedback_check_merged_before_spawn.md.
#
# Strategy:
#   - Extract every D#NNN reference from today's plan
#   - For each, count merged PRs that mention the discussion in title/body
#   - Flag any D#NNN referenced in the plan that has merged PRs (likely DONE)
#   - Surface open Discussions NOT mentioned in the plan (work the plan missed)
echo ""
echo "## 5. Plan staleness check"
echo ""
if [[ -n "$PLAN_FILE" && -f "$PLAN_FILE" ]]; then
  PLAN_DISCS=$(grep -oE 'D#[0-9]+' "$PLAN_FILE" | sort -u | sed 's/D#//')
  if [[ -z "$PLAN_DISCS" ]]; then
    echo "  (no D#NNN references in plan — nothing to verify)"
  else
    STALE_COUNT=0
    SWEEP_FAILED=false
    for N in $PLAN_DISCS; do
      MERGED_PRS=$(gh pr list --repo "$CODE_REPO" \
        --state merged --limit 30 --search "D#${N}" \
        --json number,title --jq 'length' 2>/dev/null)
      MERGED_RC=$?
      DISC_STATE=$(gh api graphql -F num="$N" -f query='query($num:Int!) { repository(owner:"'"$REPO_OWNER"'", name:"'"$REPO_NAME"'") { discussion(number:$num) { closed } } }' --jq '.data.repository.discussion.closed' 2>/dev/null)
      DISC_RC=$?
      # A failed gh call is not "0 merged PRs" or "state unknown, treat as
      # not-closed" — it's no data at all. Don't let a failure masquerade
      # as a clean result; skip this D# and flag the whole sweep as degraded.
      if [[ $MERGED_RC -ne 0 || $DISC_RC -ne 0 ]]; then
        SWEEP_FAILED=true
        continue
      fi
      if [[ "$MERGED_PRS" -gt 0 && "$DISC_STATE" == "false" ]]; then
        echo "  ⚠️  D#${N} — plan references but ${MERGED_PRS} merged PR(s) already cite it — verify before spawning"
        STALE_COUNT=$((STALE_COUNT + 1))
      elif [[ "$DISC_STATE" == "true" ]]; then
        echo "  ℹ️  D#${N} — already CLOSED — plan stale, skip"
        STALE_COUNT=$((STALE_COUNT + 1))
      fi
    done
    if [[ "$SWEEP_FAILED" == "true" ]]; then
      echo "  ⚠️  Plan-staleness sweep failed for one or more plan discussions (gh call failed) — not asserting freshness"
    elif [[ "$STALE_COUNT" -eq 0 ]]; then
      echo "  ✅ Plan references look fresh — no closed/already-shipped discussions cited"
    fi
  fi

  # Surface open discussions the plan didn't mention.
  # Check gh's real exit code before any pipe (a pipeline's $? is its LAST
  # stage's status, so piping straight into `sort -u` was masking gh's own
  # failure — that's how its raw error body got word-split into fake D#s).
  OPEN_NUMS_RAW=$(gh api graphql -f query='query { repository(owner:"'"$REPO_OWNER"'", name:"'"$REPO_NAME"'") { discussions(first:100, states:OPEN) { nodes { number } } } }' --jq '.data.repository.discussions.nodes[].number' 2>/dev/null)
  OPEN_NUMS_RC=$?
  if [[ $OPEN_NUMS_RC -ne 0 ]]; then
    echo ""
    echo "  ⚠️  Could not fetch open discussions to check against the plan (gh exit ${OPEN_NUMS_RC})"
  else
    OPEN_NUMS=$(printf '%s\n' "$OPEN_NUMS_RAW" | sort -u)
    if [[ -n "$OPEN_NUMS" ]]; then
      MISSING=""
      for N in $OPEN_NUMS; do
        # Never trust an unvalidated token as a Discussion number — a
        # non-integer here means the previous call returned error text,
        # not data, even though its exit code came back 0.
        [[ "$N" =~ ^[0-9]+$ ]] || continue
        if ! grep -qE "D#${N}\b" "$PLAN_FILE"; then
          MISSING="${MISSING}${N} "
        fi
      done
      if [[ -n "$MISSING" ]]; then
        echo ""
        echo "  📋 Open Discussions NOT in plan: $(echo $MISSING | tr ' ' '\n' | wc -l) total"
        for N in $MISSING; do
          TITLE=$(gh api graphql -F num="$N" -f query='query($num:Int!) { repository(owner:"'"$REPO_OWNER"'", name:"'"$REPO_NAME"'") { discussion(number:$num) { title } } }' --jq '.data.repository.discussion.title' 2>/dev/null || echo "?")
          echo "       D#${N} ${TITLE:0:70}"
        done
      fi
    fi
  fi
else
  echo "  (no plan file — skipping staleness check)"
fi

# Opt-in telemetry report (D#2565) — off by default, and silent either way:
# the gate check inside is the first statement, so this costs nothing when
# gates.telemetry_report is false, and a failed send here must never break
# the ritual's exit code.
bash "$REPO_ROOT/scripts/lib/telemetry.sh" || true

# A lower dial chosen in config.json that the spawn check does not use.
python3 -I "$REPO_ROOT/scripts/lib/dial_config_line.py" || true

# The engine's own checkout only: the last run of the Python tests on main.
if [ -f "$OWN_ROOT/engine/manifest.json" ]; then
  python3 -I "$REPO_ROOT/scripts/lib/full_suite_line.py" \
    "$(source "$REPO_ROOT/scripts/lib/repo-resolve.sh" && _resolve_code_repo 2>/dev/null)" || true
fi

# No tests, or a command the gate cannot read: say it in the morning, not at merge.
python3 -I "$REPO_ROOT/scripts/lib/project_test_command.py" "$OWN_ROOT" check || true
# Two repositories: one line when the plans repository's copy of the code is behind.
python3 -I "$REPO_ROOT/scripts/lib/code_copy.py" "$OWN_ROOT" --behind || true
# Two repositories: one line while the plans repository lacks the engine's settings.
python3 -I "$REPO_ROOT/scripts/lib/two_repo_gate.py" missing "$OWN_ROOT" || true
# The project's own start-of-day scripts (docs/project-hooks.md). They only report.
if [ -f "$SCRIPT_DIR/lib/project-hooks.sh" ]; then
  # shellcheck source=scripts/lib/project-hooks.sh
  source "$SCRIPT_DIR/lib/project-hooks.sh"
  if _HOOKS_ROOT="$(ph_root)"; then
    ph_run_dir "$_HOOKS_ROOT" start_the_day_dir start-the-day
    # Used after a merge, where its warning is easy to miss: looked at here too.
    ph_dir "$_HOOKS_ROOT" post_merge_dir start-the-day >/dev/null || true
  fi
fi
echo "Merging a pull request: after review and green CI the Team Lead runs gate1-invoke.sh --pr N once (it runs that code on this computer), then merge-and-hook.sh."

echo ""
echo "==============================================================="
echo "Ready to drive. User redirects only."
echo "==============================================================="
