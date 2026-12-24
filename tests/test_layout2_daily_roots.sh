#!/usr/bin/env bash
# tests/test_layout2_daily_roots.sh -- in a really installed layout 2, started
# from a subfolder of the project, the daily-work tools read and write the
# project's files, not files next to the engine code. Each check looks for the
# effect (a row, a record, a value read back), with FX_* unset.
#
# Needs python3 with requirements.txt installed. No network: gh is a stub that
# answers nothing and notes what it was asked; claude is a stub that fails.
set -uo pipefail
export FX_SKIP_MEMORY_SEED=1 BOOTSTRAP_SKIP_TEAMLOG=1

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mktemp -d)"; WORK="$(readlink -f "$WORK")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/tmp" "$WORK/home"
printf '#!/bin/sh\necho "$*" >> "%s/gh-calls"\nexit 1\n' "$WORK" > "$WORK/bin/gh"
printf '#!/bin/sh\necho "claude $*" >> "%s/claude-calls"\nexit 97\n' "$WORK" > "$WORK/bin/claude"
chmod +x "$WORK/bin/gh" "$WORK/bin/claude"
export PATH="$WORK/bin:$PATH" TMPDIR="$WORK/tmp" HOME="$WORK/home" CLAUDE_BIN="$WORK/bin/claude"
unset LOOP_BOOTSTRAP_LAYOUT FX_LAYOUT FX_PROJECT_ROOT FX_ENGINE_DIR
unset AUTONOMOUS_TEAM_STATE_DIR AUTONOMOUS_TEAM_REPO AUTONOMOUS_TEAM_REPO_ROOT REPO_ROOT

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { local d="$1"; shift; if "$@" >"$WORK/check.out" 2>&1; then ok "$d"; else bad "$d"; sed 's/^/        /' "$WORK/check.out" | tail -15; fi; }

P="$WORK/project"; E="$P/.fulcrumaxe/engine"; T="$P/.autonomous-team"
git init -q -b main "$P"
printf '# my project\n' > "$P/README.md"
if ! bash "$SRC/loop-bootstrap/bootstrap.sh" --repo acme/widget --layout 2 "$P" >"$WORK/boot.log" 2>&1; then
  bad "install"; tail -25 "$WORK/boot.log"; echo "daily roots: $PASS passed, $FAIL failed"; exit 1
fi
mkdir -p "$P/src/deep"; cd "$P/src/deep" || exit 1
# What coldstart would record: the project's state folder.
python3 - "$T/project.json" "$WORK/state" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["state_dir"] = sys.argv[2]
json.dump(d, open(p, "w"), indent=2)
PY
mkdir -p "$WORK/state"
python3 "$E/fx_engine/state_owner.py" claim "$WORK/state" >"$WORK/claim.log" 2>&1 || { bad "state folder claim"; cat "$WORK/claim.log"; }

# -- the agent feed --------------------------------------------------------
python3 "$E/fx_engine/agent_log.py" write --agent a1 --role executor --event spawn_attempt --detail feed-check >/dev/null 2>&1
check "an agent event lands in the project's feed" grep -q feed-check "$T/agent-feed.jsonl"

# -- the retry policy the project set --------------------------------------
python3 - "$T/config.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d.setdefault("policies", {}).setdefault("executor", {})["retry"] = {"max_retries": 7}
json.dump(d, open(p, "w"), indent=2)
PY
retries="$(PYTHONPATH="$E" python3 -c 'from fx_engine.agent_retry import load_retry_policy as l; print(l("executor").max_retries)' 2>&1)"
check "the project's retry policy is read ($retries)" test "$retries" = 7

# -- loop run records ------------------------------------------------------
python3 "$E/fx_engine/loop_runs.py" start >/dev/null 2>&1
check "a loop run is recorded in the project" sh -c 'ls "$1"/loop-runs/*.json' _ "$T"

# -- scheduled job runs, written and read ----------------------------------
DISPATCHER_HASH_CACHE_FILE="$WORK/hash" DISPATCHER_JOBS_CACHE_FILE="$WORK/jobs.json" \
  bash "$E/scripts/schedule/dispatcher.sh" >"$WORK/dispatch.log" 2>&1
check "the dispatcher's run log is the project's" grep -q '"job":"dispatcher"' "$T/scheduled-jobs/runs.jsonl"
check "no run log appears beside the engine code" test ! -e "$E/.autonomous-team/scheduled-jobs/runs.jsonl"
check "the job status reader sees that run" env PYTHONPATH="$E" python3 -c '
from fx_engine.scheduled_jobs_status import read_run_log
assert any(r.get("job") == "dispatcher" for r in read_run_log())'
check "the job statistics take that run in" env PYTHONPATH="$E" python3 -c '
from fx_engine.stats import scheduled_jobs as s
s.ensure_table()
assert s.ingest_run_log() >= 1'

# -- the metrics tick ------------------------------------------------------
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf '{"ts":"%s","agents_spawned":0}\n' "$now" > "$T/loop-metrics.jsonl"
tick="$(bash "$E/scripts/interactive-metrics-tick.sh" --dry-run 2>&1)"
printf '%s\n' "$tick" > "$WORK/tick.log"
check "the tick computes its ratio from the project's metrics" grep -Eq '"scan_to_spawn_ratio": ?1(\.0)?[,}]' "$WORK/tick.log"

# -- the repository the project names --------------------------------------
: > "$WORK/gh-calls"
python3 "$E/scripts/sweep-premature-closes.py" --json >"$WORK/sweep.log" 2>&1
check "the premature-close sweep asks about the project's repository" grep -q widget "$WORK/gh-calls"
check "the accuracy backfill takes the project's repository" python3 -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("b", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
assert m.REPO == "acme/widget", m.REPO' "$E/scripts/backfill-accuracy.py"

# -- the self-observe block an agent is given ------------------------------
# shellcheck disable=SC1091
( source "$E/scripts/lib/self-observe-gate.sh" && self_observe_gate_block --shadow "$E" "$P" ) \
  | sed -n '/^```bash$/,/^```$/p' | sed '1d;$d' > "$WORK/observe.sh"
transcripts="$HOME/.claude/projects/${P//\//-}/s1/subagents"; mkdir -p "$transcripts"
printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"done"}]}}\n' \
  > "$transcripts/agent-abc123.jsonl"
WORKTREE_PATH="$P/agent-abc123" YOUR_ROLE=executor bash "$WORK/observe.sh" >"$WORK/observe.log" 2>&1
check "the block finds the engine and runs its analyst" sh -c '! grep -Eq "no engine|can.t open|No such file|failed \(rc=" "$1"' _ "$WORK/observe.log"
# No transcript: the skip must be counted, not lost.
WORKTREE_PATH="$P/agent-none" YOUR_ROLE=executor bash "$WORK/observe.sh" >>"$WORK/observe.log" 2>&1
check "a skipped self-observation is counted" env PYTHONPATH="$E" python3 -c '
from fx_engine import state_paths
import duckdb
con = duckdb.connect(str(state_paths.STATS_DB), read_only=True)
tables = [t[0] for t in con.execute("show tables").fetchall()]
rows = sum(con.execute(f"select count(*) from {t} where metric = ?", ["retro_skip"]).fetchone()[0]
           for t in tables if "metric" in [c[0] for c in con.execute(f"describe {t}").fetchall()])
assert rows >= 1, tables'

check "claude was never started" test ! -e "$WORK/claude-calls"
[ "$FAIL" -eq 0 ] || { echo "--- observe.log"; tail -15 "$WORK/observe.log"; echo "--- tick"; tail -5 "$WORK/tick.log"; echo "--- sweep"; tail -8 "$WORK/sweep.log"; }
echo "daily roots: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
