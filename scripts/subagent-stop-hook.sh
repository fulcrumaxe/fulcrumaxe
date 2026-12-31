#!/usr/bin/env bash
# subagent-stop-hook.sh — SubagentStop hook wrapper for Claude Code.
#
# INPUT CONTRACT (stdin):
#   JSON object emitted by Claude Code when a subagent finishes. All six
#   fields below are ones Claude Code actually sends (D#2238 — the previous
#   version of this contract only listed four, and the hook read none of
#   the two that carry the subagent's own identity and output):
#     {
#       "hook_event_name": "SubagentStop",
#       "session_id": "<parent session id>",
#       "transcript_path": "/path/to/parent/transcript.jsonl",
#       "cwd": "/path/to/worktree",
#       "agent_id": "<subagent id>",
#       "agent_type": "<role>",
#       "last_assistant_message": "<subagent's final message text>"
#     }
#   `session_id` and `transcript_path` are the PARENT session's — identical
#   across every subagent spawned from one session. The subagent's own role,
#   verdict, and output live in `agent_type` / `agent_id` /
#   `last_assistant_message` instead. See scripts/lib/subagent_payload.py
#   for how these are resolved into an agent_run row.
#
# OUTPUT CONTRACT:
#   Always exits 0. Never blocks subagent completion.
#   Calls post-agent-hook.sh with real fields resolved from the payload —
#   the <!-- AGENT_OUTPUT --> envelope in last_assistant_message when
#   present, agent_type as a fallback role, or verdict=unknown when neither
#   is available.
#
# Idempotency:
#   event-id is derived as "<role>-<discussion>-<agent_id>" when agent_id is
#   present (D#2238 — this is what actually disambiguates concurrent
#   subagents sharing one parent session_id), falling back to
#   "<role>-<discussion>-<session_id>-<nanos>" when it is not.
#   post-agent-hook.sh's hook_event_init is a no-op on duplicate event-ids.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# SUBAGENT_STOP_REPO_ROOT_OVERRIDE is a test-only seam (unset in production):
# find_own_usage()'s ~/.claude/projects/<slug(repo_root)>/... lookup needs the
# MAIN checkout's path to match the slug Claude Code actually used when it
# wrote a subagent's own transcript -- a worktree replaying a real captured
# payload for D#2238 acceptance item 6 has a different $SCRIPT_DIR/.. than
# the main checkout the payload was originally captured under.
# The override is the test seam for the project data too (the stats dir below).
PROJECT_ROOT="${SUBAGENT_STOP_REPO_ROOT_OVERRIDE:-}"
# An installed engine serves the project it sits in. An agent can stop inside a
# worktree of its own, which holds a second copy of the engine when the install is
# committed: resolved from there, the whole hook gave up and its slot stayed taken.
case "$SCRIPT_DIR" in
  */.fulcrumaxe/engine/scripts)
    export FX_PROJECT_ROOT="${SCRIPT_DIR%/.fulcrumaxe/engine/scripts}"
    unset FX_LAYOUT FX_ENGINE_DIR ;;
esac
# shellcheck disable=SC1091  # scripts/lib/project-root.sh
source "$SCRIPT_DIR/lib/project-root.sh" || exit 1
# Claude Code files transcripts under the project's path, not the engine folder's.
REPO_ROOT="${SUBAGENT_STOP_REPO_ROOT_OVERRIDE:-$(fx_own_project_root)}"
[ -n "$PROJECT_ROOT" ] || PROJECT_ROOT="$(fx_project_root)" || exit 1

# A log filter must never stop the work: without it, read the rest and write nothing.
_filtered() { python3 "$SCRIPT_DIR/../hooks/log_redaction.py" 2>/dev/null || true; cat >/dev/null; }

# ── 1. Parse stdin JSON ────────────────────────────────────────────────────────
STDIN_JSON=$(cat)

# ---- 0. Debug: write stdin to /tmp for inspection (opt-in only) ----
# Set SUBAGENT_STOP_DEBUG=1 to enable. Never runs unconditionally.
if [[ -n "${SUBAGENT_STOP_DEBUG:-}" ]]; then
  _DEBUG_TS=$(date +%s)
  _DEBUG_FILE="/tmp/subagent-stop-debug-${_DEBUG_TS}.json"
  (umask 077; printf '%s' "$STDIN_JSON" | _filtered > "$_DEBUG_FILE") 2>/dev/null || true
fi

# ── 2. Resolve role / verdict / tokens from the payload ────────────────────────
# All the parsing logic lives in scripts/lib/subagent_payload.py (mirrors the
# scripts/lib/transcript_event_id.py precedent) so it's unit-testable outside
# a shell heredoc. One call resolves the payload to a JSON object; a second
# flattens it to unit-separator-delimited fields for `read` to unpack — cheap,
# and avoids any shell-quoting of agent-authored content (subagent_payload.py
# already sanitized everything here; this step never re-parses raw payload
# text). subagent_payload.py itself never raises, so on any failure here
# (e.g. python3 missing) the field list degrades to sixteen empty strings,
# which downstream still resolves to the same role=unknown/verdict=unknown
# skip path this script has always had for unreadable input.
FIELD_LIST="session_id transcript_path agent_id role verdict discussion pr files self_observed input_tokens output_tokens cache_read_tokens cache_write_tokens cache_creation_tokens first_write_turn parse_ok own_transcript_path tool_uses sources_count claimed_artifact"
# Finding and reading the agent's transcript is bounded: past the limit the report
# is read without it, and the stop goes on.
READ_LIMIT="${FX_STOP_READ_TIMEOUT_S:-20}"
_resolve() { timeout -k 2 "$1" python3 "$SCRIPT_DIR/lib/subagent_payload.py" "$REPO_ROOT" <<<"$STDIN_JSON" 2>/dev/null; }
SEARCH_TIMED_OUT=0
RESOLVED=$(_resolve "$READ_LIMIT") || {
  SEARCH_TIMED_OUT=1
  echo "[subagent-stop-hook] transcript not read within ${READ_LIMIT}s; going on without it" >&2
  RESOLVED=$(FX_NO_TRANSCRIPT_SEARCH=1 _resolve 10)
}
FLAT=$(printf '%s' "$RESOLVED" | python3 -c "
import json, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    d = {}
fields = sys.argv[1].split()
def _strip_ctrl(s):
    # D#1791 security review: strip the \x1f record delimiter and both
    # newline forms from every field before joining. An agent controls
    # several of these values (files_touched, discussion, pr, ...) via its
    # own AGENT_OUTPUT envelope. Left unstripped, an embedded newline makes
    # the downstream read (a single-line here-string consumer) truncate the
    # record -- every field after the one containing it silently goes empty,
    # so a security-relevant field placed late in this list (like tool_uses)
    # reads as unknown instead of its real value. An embedded \x1f is worse:
    # it inserts an extra field boundary, shifting every following field by
    # one position, and the shifted-in garbage reaching an int-typed CLI
    # flag downstream aborts that call entirely. This \x1f-join-plus-read
    # transport predates tool_uses; sanitizing here (once, for every field)
    # is what keeps the next field added to FIELD_LIST from inheriting the
    # same hole.
    return s.replace('\x1f', '').replace('\n', '').replace('\r', '')
def fmt(k):
    v = d.get(k)
    if k in ('self_observed', 'parse_ok'):
        raw = 'true' if v else 'false'
    elif k in ('first_write_turn', 'tool_uses'):
        raw = '' if v is None else str(int(v))
    else:
        raw = '' if v is None else str(v)
    return _strip_ctrl(raw)
print('\x1f'.join(fmt(k) for k in fields))
" "$FIELD_LIST" 2>/dev/null)
if [[ -z "$FLAT" ]]; then
  # Twenty empty fields — same count as FIELD_LIST — so `read` below never
  # runs short and leaves a trailing variable unset under `set -u`.
  FLAT=$(printf '\x1f%.0s' $(seq 1 19))
fi
IFS=$'\x1f' read -r SESSION_ID TRANSCRIPT_PATH AGENT_ID ROLE VERDICT DISCUSSION PR FILES \
  SELF_OBSERVED INPUT_TOKENS OUTPUT_TOKENS CACHE_READ_TOKENS CACHE_WRITE_TOKENS \
  CACHE_CREATION_TOKENS FIRST_WRITE_TURN PARSE_OK OWN_TRANSCRIPT_PATH TOOL_USES \
  SOURCES_COUNT CLAIMED_ARTIFACT <<< "$FLAT"
SESSION_ID="${SESSION_ID:-unknown}"
ROLE="${ROLE:-unknown}"
VERDICT="${VERDICT:-unknown}"
INPUT_TOKENS="${INPUT_TOKENS:-0}"
OUTPUT_TOKENS="${OUTPUT_TOKENS:-0}"
CACHE_READ_TOKENS="${CACHE_READ_TOKENS:-0}"
CACHE_WRITE_TOKENS="${CACHE_WRITE_TOKENS:-0}"
CACHE_CREATION_TOKENS="${CACHE_CREATION_TOKENS:-0}"
SELF_OBSERVED="${SELF_OBSERVED:-false}"
PARSE_OK="${PARSE_OK:-false}"

# A finished agent lets go of its files (scripts/lib/worktree-claims.sh).
if [[ -n "${OWN_TRANSCRIPT_PATH:-}" ]]; then
  timeout -k 2 "$READ_LIMIT" bash "$SCRIPT_DIR/lib/worktree-claims.sh" mark-finished "$OWN_TRANSCRIPT_PATH" "$REPO_ROOT" "${AGENT_ID:-}" >/dev/null 2>&1 || true
fi

# ── 3. Derive idempotent event-id ─────────────────────────────────────────────
# Canonical format: {role}-{disc}-{timestamp}  (set by spawn-agent.sh start_run)
# The spawn prompt injects "hook_event_id=...". Its position in the assembled
# prompt is not contractual — prompt_builder.py emits later sections (e.g.
# prompt_manifest) after it by design. Recovery is a shape-validated scan
# (scripts/lib/transcript_event_id.py) over the transcript that accepts only
# the canonical <role>-<disc>-<unix_ts> shape, so complete_run() updates the
# same row that start_run() inserted regardless of where the tag lands.
# Falls back to {role}-{disc}-{session_id} when the tag is absent (legacy
# transcripts, non-worktree agents).
#
# EVENT_ID is always set in the if/else below. Initialize to empty here so that
# set -u cannot fire on any early-exit or unexpected code path before we reach
# POST_HOOK_ARGS.  The guard below the if/else catches the unreachable-but-belt-
# and-suspenders case where it is still empty.
EVENT_ID=""
SPAWN_EVENT_ID=""
# D#2247: TRANSCRIPT_PATH is the PARENT session's transcript, which never
# carries the hook_event_id tag — only the subagent's OWN transcript does
# (the spawn prompt reaches the agent as a file reference, and the tag shows
# up in the tool_result of the agent reading its own prompt file, which only
# lands in the subagent's own transcript). Prefer OWN_TRANSCRIPT_PATH when
# subagent_payload.py found one; fall back to TRANSCRIPT_PATH so a missing
# own transcript still yields an empty SPAWN_EVENT_ID and today's fallback
# path, never an error.
_EVID_SRC="${OWN_TRANSCRIPT_PATH:-}"
[[ -n "$_EVID_SRC" && -f "$_EVID_SRC" ]] || _EVID_SRC="$TRANSCRIPT_PATH"
if [[ -n "$_EVID_SRC" && -f "$_EVID_SRC" ]]; then
  # D#1784 Phase 2: the extraction logic (including tool_result-aware block
  # walking, since hook_event_id= arrives inside a tool_result payload, not
  # a text block) now lives in scripts/lib/transcript_event_id.py, shared
  # with scripts/cron/backfill-agent-runs.sh so the bug can't recur twice.
  SPAWN_EVENT_ID=$(timeout -k 2 "$READ_LIMIT" python3 "$SCRIPT_DIR/lib/transcript_event_id.py" "$_EVID_SRC" 2>/dev/null || echo "")
fi
unset _EVID_SRC

DISC_PART="${DISCUSSION:-0}"
if [[ -n "$SPAWN_EVENT_ID" ]]; then
  # Canonical path: use the same event_id spawn-agent.sh wrote to start_run().
  EVENT_ID="$SPAWN_EVENT_ID"

  # Bug A fix: if AGENT_OUTPUT envelope was absent and role is still unknown,
  # extract the role from the spawn event-id.  spawn-agent.sh encodes role as
  # the first segment of "<role>-<disc>-<timestamp>", so we parse it back out.
  # This gives accurate telemetry for prose-only agents (PM, reviewers, etc.)
  # that never emit an AGENT_OUTPUT envelope.
  if [[ "$ROLE" == "unknown" ]]; then
    ROLE_FROM_EVENT_ID=$(python3 -c "
import sys, re
evid = sys.argv[1]
# Format: <role>-<disc_or_nod>-<unix_ts>
# disc and ts are both numeric (or 'nod'), role is the prefix before the
# first numeric/nod segment.  Split on '-' and collect leading non-numeric tokens.
parts = evid.split('-')
role_parts = []
for p in parts:
    if re.match(r'^[0-9]+$', p) or p == 'nod':
        break
    role_parts.append(p)
role = '-'.join(role_parts)
# Sanity: only trust the extracted role if it looks like a real agent role
# (1-25 chars, lowercase letters and hyphens, not 'unknown').
if role and re.match(r'^[a-z][a-z-]{0,24}$', role) and role != 'unknown':
    print(role)
else:
    print('unknown')
" "$SPAWN_EVENT_ID" 2>/dev/null || echo "unknown")
    if [[ "$ROLE_FROM_EVENT_ID" != "unknown" ]]; then
      ROLE="$ROLE_FROM_EVENT_ID"
    fi
  fi
else
  # Fallback path for agents not spawned via spawn-agent.sh (no hook_event_id
  # in transcript).
  #
  # Component guard: ROLE/DISC_PART are agent-authored (envelope.agent /
  # envelope.discussion) and unvalidated. Substitute in the id-forming copy
  # only — reject would drop the row (D#1784); --role "$ROLE" below still
  # carries the true value, so this can't misattribute telemetry.
  _ID_ROLE="$ROLE"; [[ "$ROLE" =~ ^[a-z][a-z-]{0,24}$ ]] || { echo "[subagent-stop-hook] WARNING: non-canonical ROLE '$ROLE' substituted for event id" >&2; _ID_ROLE="unknown"; }
  _ID_DISC="$DISC_PART"; [[ "$DISC_PART" =~ ^[0-9]+$ ]] || { echo "[subagent-stop-hook] WARNING: non-canonical DISC_PART '$DISC_PART' substituted for event id" >&2; _ID_DISC="0"; }

  if [[ -n "$AGENT_ID" ]]; then
    # D#2238: agent_id already came back from subagent_payload.py validated
    # against ^[A-Za-z0-9_-]{1,64}$, so it's deterministic AND unique per
    # subagent -- this is the actual fix for the 179 daily collisions where
    # every subagent in one parent session shared the same session_id.
    EVENT_ID="${_ID_ROLE}-${_ID_DISC}-${AGENT_ID}"
  else
    # No agent_id either (pre-D#2238 payload shape, or a fixture that omits
    # it): keep the nanosecond-timestamp fallback so concurrent unknown-role
    # agents in the same parent session still never share an event-id.  The
    # old formula was "${ROLE}-${DISC_PART}-${SESSION_ID}" -- when role was
    # "unknown" for multiple subagents in the same session they all produced
    # "unknown-0-<sessid>" and post-agent-hook.sh deduped all but the first.
    _FALLBACK_NANOS=$(python3 -c "import time; print(int(time.time_ns()))" 2>/dev/null \
                      || date +%s%N 2>/dev/null \
                      || date +%s)
    EVENT_ID="${_ID_ROLE}-${_ID_DISC}-${SESSION_ID}-${_FALLBACK_NANOS}"
    unset _FALLBACK_NANOS
  fi
  unset _ID_ROLE _ID_DISC
fi

# ── 3z. Measure the agent from its own transcript ────────────────────────────
# Before the noise filter below: an agent with no report did its work too. Its
# row is found by its real id, and post-agent-hook.sh is told that id.
# A dry run with no state dir of its own would write into the real one: skip it.
unset FX_REAL_AGENT_ID
# The project names its state folder; without it the row would go to the default one.
_agent_stats() {(
  [[ ! -f "$SCRIPT_DIR/lib/state-dir.sh" ]] || source "$SCRIPT_DIR/lib/state-dir.sh" || exit 1
  timeout -k 2 "$1" python3 "$SCRIPT_DIR/../fx_engine/agent_run_measured.py" "${@:2}" <<<"$STDIN_JSON" >/dev/null 2>&1
)}
if [[ -n "$AGENT_ID" ]] \
   && [[ "${SUBAGENT_STOP_DRY_RUN:-0}" != "1" || -n "${AUTONOMOUS_TEAM_STATE_DIR:-}" ]]; then
  if [[ -n "${OWN_TRANSCRIPT_PATH:-}" ]]; then
    _agent_stats 30 stopped --payload-stdin \
      --agent-id "$AGENT_ID" --transcript "$OWN_TRANSCRIPT_PATH" --role "$ROLE" \
      --event-id "$SPAWN_EVENT_ID" --discussion "${DISCUSSION:-}" --pr "${PR:-}" \
      && export FX_REAL_AGENT_ID="$AGENT_ID"
    # What earlier stops left over, on a short share of its own.
    _agent_stats 8 earlier --skip "$AGENT_ID" || true
  elif [[ "$SEARCH_TIMED_OUT" == 1 ]]; then
    _agent_stats 30 seen --agent-id "$AGENT_ID"  # so it shows as "end not seen"
  fi
fi

# ── 3a. Engine bridge: agent_stopped (facts only; never changes this hook's exit status) ──
# A dry run (tests) with no state dir of its own would write into the real one: skip it then.
[[ "${SUBAGENT_STOP_DRY_RUN:-0}" == "1" && -z "${AUTONOMOUS_TEAM_STATE_DIR:-}" ]] && AGENT_ID_EMIT="" || AGENT_ID_EMIT="$AGENT_ID"
[[ -n "$AGENT_ID_EMIT" ]] && timeout 10 python3 "$SCRIPT_DIR/lib/engine_agent_events.py" stopped \
  --agent-id "$AGENT_ID" --role "$ROLE" --verdict "$VERDICT" --discussion "${DISCUSSION:-}" --pr "${PR:-}" \
  --transcript "${TRANSCRIPT_PATH:-}" --session "$SESSION_ID" --repo-root "$REPO_ROOT" \
  >/dev/null 2>&1 </dev/null || true

# ── 3a2. Release the agent's fleet slot ──────────────────────────────────────
# Before the noise filter below: an agent with no report and no spawn tag still
# holds a row. By event id when known, else by role (fx_engine/fleet/signoff.py).
# A dry run with no fleet folder of its own would touch the real one: skip it.
FLEET_SIGNOFF_DONE=0
if [[ "${SUBAGENT_STOP_DRY_RUN:-0}" != "1" || -n "${AUTONOMOUS_FLEET_STATE_DIR:-}" ]]; then
  ENGINE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
  PYTHONPATH="$ENGINE_ROOT" timeout 10 python3 -m fx_engine.fleet.signoff "$PROJECT_ROOT" "$SPAWN_EVENT_ID" \
    <<<"$STDIN_JSON" >/dev/null 2>&1 && FLEET_SIGNOFF_DONE=1
fi
# post-agent-hook.sh must not release a second row for this stop.
export FLEET_SIGNOFF_DONE

# ── 3b. Drop pure-noise rows (unknown:unknown with no spawn context) ──────────
# Task-tool sub-agents, native sub-spawns, and the parent Team Lead session all
# fire SubagentStop without embedding a hook_event_id or AGENT_OUTPUT envelope.
# These produce role=unknown / verdict=unknown / tokens=0/0 — 94% of agent_end
# rows in the feed — with no useful info to record.  Skip the agent-feed write
# entirely and append a lightweight counter row to the stats file instead so
# the volume is observable without polluting the feed.
if [[ "$ROLE" == "unknown" && "$VERDICT" == "unknown" && -z "$SPAWN_EVENT_ID" && "$PARSE_OK" != "true" ]]; then
  _STATS_DIR="$PROJECT_ROOT/.autonomous-team/stats"
  _STATS_DATE=$(date -u +%Y-%m-%d 2>/dev/null || echo "unknown-date")
  _STATS_FILE="$_STATS_DIR/unknown_subagent_stops-${_STATS_DATE}.jsonl"
  mkdir -p "$_STATS_DIR" 2>/dev/null || true
  python3 -c "
import json, time, sys
row = {
    'ts': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
    'session_id': sys.argv[1],
    'transcript_path': sys.argv[2],
    'agent_id': sys.argv[3],
}
print(json.dumps(row))
" "$SESSION_ID" "${TRANSCRIPT_PATH:-}" "${AGENT_ID:-}" >> "$_STATS_FILE" 2>/dev/null || true
  # Debug-level stderr trace — only visible when caller captures stderr
  echo "[subagent-stop-hook] skipped unknown:unknown row (no spawn context) session=$SESSION_ID" >&2
  exit 0
fi

# ── 4. Call post-agent-hook.sh (or dry-run for tests) ────────────────────────
# Belt-and-suspenders: EVENT_ID must be non-empty by now.  If it somehow is not
# (e.g. a future refactor breaks the if/else above), fail loudly instead of
# silently passing an empty string to --event-id and creating literal-named files.
: "${EVENT_ID:?subagent-stop-hook: EVENT_ID is unset or empty — this is a bug}"

POST_HOOK_ARGS=(
  --role     "$ROLE"
  --verdict  "$VERDICT"
  --event-id "$EVENT_ID"
  --input-tokens  "$INPUT_TOKENS"
  --output-tokens "$OUTPUT_TOKENS"
  --cache-read-tokens  "$CACHE_READ_TOKENS"
  --cache-write-tokens "$CACHE_WRITE_TOKENS"
  --self-observed "$SELF_OBSERVED"
)
[[ "${CACHE_CREATION_TOKENS:-0}" -gt 0 ]] 2>/dev/null && POST_HOOK_ARGS+=(--cache-creation-tokens "$CACHE_CREATION_TOKENS")
[[ -n "$DISCUSSION"      ]] && POST_HOOK_ARGS+=(--discussion "$DISCUSSION")
[[ -n "$PR"              ]] && POST_HOOK_ARGS+=(--pr "$PR")
[[ -n "$FILES"           ]] && POST_HOOK_ARGS+=(--files "$FILES")
[[ -n "$FIRST_WRITE_TURN" ]] && POST_HOOK_ARGS+=(--first-write-turn "$FIRST_WRITE_TURN")
# Tri-state (D#1791): TOOL_USES is empty string when subagent_payload.py
# resolved tool_uses to None (own transcript absent/unreadable) — never pass
# --tool-uses in that case, so post-agent-hook.sh's own default stays empty
# and agent_run.tool_uses is written NULL, not 0. A resolved "0" is
# non-empty and IS forwarded, exactly like FIRST_WRITE_TURN above.
[[ -n "$TOOL_USES" ]] && POST_HOOK_ARGS+=(--tool-uses "$TOOL_USES")
# D#1791 PR 3: the wiring gap PR 2 shipped disclosed but left open — the
# default SubagentStop path never passed anything for the envelope
# fabrication detector's sources_count/claimed_artifact to see, so
# check_impossible_sources always evaluated sources_count=0 here regardless
# of what the envelope actually claimed. SOURCES_COUNT/CLAIMED_ARTIFACT are
# subagent_payload.py's own extraction (fx_engine.envelope_check's
# extract_sources_count/extract_claimed_artifact run on the PARSED
# envelope), not raw prose, and always forwarded — SOURCES_COUNT is never
# empty except in the total-parse-failure fallback (matching FILES/PR/etc
# above) — 0 is the correct, forwarded value for "no sources" on every
# real resolve(). An empty CLAIMED_ARTIFACT correctly means "none claimed".
[[ -n "$SOURCES_COUNT" ]] && POST_HOOK_ARGS+=(--sources-count "$SOURCES_COUNT")
[[ -n "$CLAIMED_ARTIFACT" ]] && POST_HOOK_ARGS+=(--claimed-artifact "$CLAIMED_ARTIFACT")

# A resumed agent stops again under the same event id. The stop key tells that
# new result from the same stop delivered a second time.
IFS='|' read -r STOP_KEY REPORT_HEAD <<<"$(timeout 10 python3 "$SCRIPT_DIR/lib/stop_key.py" "${OWN_TRANSCRIPT_PATH:-}" <<<"$STDIN_JSON" 2>/dev/null || true)"
[[ -n "$STOP_KEY" ]] && POST_HOOK_ARGS+=(--stop-key "$STOP_KEY")
[[ -n "$REPORT_HEAD" ]] && POST_HOOK_ARGS+=(--report-head "$REPORT_HEAD")
# The event id can differ between stops of one agent (no spawn tag: it is built
# from the report), so what was already counted is noted under the agent's id.
[[ -n "$STOP_KEY" && -n "$AGENT_ID" ]] && POST_HOOK_ARGS+=(--agent-id "$AGENT_ID")

# SUBAGENT_STOP_DRY_RUN=1 — test mode: write resolved args JSON to
# SUBAGENT_STOP_ARGS_FILE instead of calling post-agent-hook.sh.
if [[ "${SUBAGENT_STOP_DRY_RUN:-0}" == "1" && -n "${SUBAGENT_STOP_ARGS_FILE:-}" ]]; then
  # D#2168: this write used to redirect stderr to /dev/null and swallow the
  # exit status with `|| true`, so an unwritable SUBAGENT_STOP_ARGS_FILE
  # looked identical from the outside to section 3b's legitimate noise-drop —
  # the original filing had no way to tell "the hook chose not to write"
  # from "the hook crashed trying to write". Capture the callee's stderr and
  # status instead and surface both, the same shape the real
  # post-agent-hook.sh call below already uses (D#2111). SUBAGENT_STOP_DRY_RUN
  # is test-only (never set in production), so exiting non-zero here does not
  # touch this script's "always exit 0" contract for the real hook path.
  _DRY_RUN_ERR=$(python3 -c "
import json, sys
args = sys.argv[1:]
d = {}
i = 0
while i < len(args):
    key = args[i].lstrip('-').replace('-', '_')
    if i+1 < len(args) and not args[i+1].startswith('--'):
        d[key] = args[i+1]
        i += 2
    else:
        d[key] = True
        i += 1
# Coerce numeric fields
for k in ('input_tokens','output_tokens','cache_read_tokens','cache_write_tokens','cache_creation_tokens'):
    if k in d:
        try: d[k] = int(d[k])
        except: pass
with open('${SUBAGENT_STOP_ARGS_FILE}', 'w') as f:
    json.dump(d, f, indent=2)
" "${POST_HOOK_ARGS[@]}" 2>&1 1>/dev/null)
  _DRY_RUN_RC=$?
  if [[ "$_DRY_RUN_RC" -ne 0 ]]; then
    echo "[subagent-stop-hook] dry-run args write failed (exit $_DRY_RUN_RC) writing ${SUBAGENT_STOP_ARGS_FILE}: ${_DRY_RUN_ERR}" >&2
    exit "$_DRY_RUN_RC"
  fi
else
  # D#2111: the old fixed-path tee target had exactly one writer and zero
  # readers — every concurrent agent clobbered it, and
  # `|| true` discarded the exit code on top of that. `set -uo pipefail`
  # (line 23) is already active here, so PIPESTATUS[0] is the real callee
  # status regardless of the tee; the only thing `|| true` was hiding was
  # that status. Scope the log by EVENT_ID (already guaranteed unique per
  # run — see the fallback-nanos comment above) so concurrent agents don't
  # overwrite each other, and name the hook, its exit status, and its own
  # tail lines when it aborts, whatever the abort cause. Tail rather than
  # the single last line: some abort sites (e.g. post-agent-hook.sh's own
  # "Unknown argument: $1" arg-parsing exit) print a second, less useful
  # "Usage:" line after the actual cause. This mirrors merge-and-hook.sh:
  # 333-341's tee + PIPESTATUS[0] + named-warning shape.
  _PAH_LOG="${TMPDIR:-/tmp}/post-agent-hook-${EVENT_ID}.err"
  bash "$SCRIPT_DIR/post-agent-hook.sh" "${POST_HOOK_ARGS[@]}" 2>&1 | _filtered > "$_PAH_LOG"
  _PAH_RC="${PIPESTATUS[0]}"
  if [[ "$_PAH_RC" -ne 0 ]]; then
    _PAH_TAIL=$(tail -5 "$_PAH_LOG" 2>/dev/null)
    echo "[subagent-stop-hook] post-agent-hook failed (exit $_PAH_RC): ${_PAH_TAIL} (log: $_PAH_LOG)" >&2
  fi
fi

# Always exit 0 — never block subagent completion
exit 0
