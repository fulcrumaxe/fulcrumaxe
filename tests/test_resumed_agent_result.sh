#!/usr/bin/env bash
# tests/test_resumed_agent_result.sh -- an agent that is resumed and stops again
# has its new result counted; the same stop delivered twice counts once.
#
# Runs the real SubagentStop hook, and through it post-agent-hook.sh, in a
# throwaway copy of the engine with its own state folder. gh and claude are
# stand-ins that fail; the budget record and the team log only note their calls.
#
# Usage: bash tests/test_resumed_agent_result.sh

set -uo pipefail

SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
RUN="$$-$(date +%s)"
trap 'rm -rf "$TMP"; rm -f /tmp/post-agent-hook-*"$RUN"*.err' EXIT

PASS=0
FAIL=0
is() { # <what> <expected> <got>
  if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; PASS=$((PASS+1))
  else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi
}

PROJ="$TMP/proj"
mkdir -p "$PROJ/.autonomous-team" "$TMP/bin" "$TMP/home" "$TMP/state" "$TMP/fleet" "$TMP/session/tasks"
cp -r "$SOURCE_ROOT/scripts" "$SOURCE_ROOT/fx_engine" "$PROJ/"
printf '{"repo": "example/throwaway"}\n' > "$PROJ/.autonomous-team/project.json"
printf '{"repo": "example/throwaway"}\n' > "$PROJ/.autonomous-team/config.json"
git -C "$PROJ" init -q

for name in claude tmux systemctl crontab; do printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/$name"; done
printf '#!/bin/sh\necho "$*" >> "%s/gh.log"\nexit 1\n' "$TMP" > "$TMP/bin/gh"
chmod +x "$TMP/bin/"*
printf '#!/usr/bin/env bash\necho "$*" >> "%s/spend.log"\n' "$TMP" > "$PROJ/scripts/record-agent-result.sh"
printf '#!/usr/bin/env bash\necho "$*" >> "%s/teamlog.log"\n' "$TMP" > "$PROJ/scripts/rotate-team-log.sh"
: > "$TMP/session/parent.jsonl"

# turn <agent> <role> <discussion> <verdict|-> [pr]: one more reply in the
# agent's own transcript, and the payload of the stop that follows it.
turn() {
  python3 -c '
import json, sys
tmp, agent, role, disc, verdict, pr = sys.argv[1:7]
text = "Nothing to report."
if verdict != "-":
    env = {"agent": role, "discussion": int(disc), "verdict": verdict}
    if pr:
        env["pr"] = int(pr)
    text = "<!-- AGENT_OUTPUT -->\n```json\n%s\n```\n<!-- /AGENT_OUTPUT -->" % json.dumps(env)
own = "%s/session/tasks/%s.jsonl" % (tmp, agent)
with open(own, "a") as fh:
    fh.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "content": text,
                         "usage": {"input_tokens": 100, "output_tokens": 10}}}) + "\n")
with open("%s/%s.payload" % (tmp, agent), "w") as fh:
    json.dump({"hook_event_name": "SubagentStop", "session_id": "sess-" + agent,
               "transcript_path": tmp + "/session/parent.jsonl", "agent_id": agent,
               "agent_type": role, "last_assistant_message": text}, fh)
' "$TMP" "$1" "$2" "$3" "$4" "${5:-}"
}

# deliver <agent>: hand the latest stop payload to the hook.
deliver() {
  ( cd "$PROJ" && env -u FX_PROJECT_ROOT -u FX_LAYOUT -u FX_ENGINE_DIR -u HOOK_EVENT_DIR -u WORKTREE_ID \
      -u AUTONOMOUS_TEAM_REPO -u AUTONOMOUS_TEAM_REPO_ROOT \
      PATH="$TMP/bin:$PATH" CLAUDE_BIN="$TMP/bin/claude" HOME="$TMP/home" \
      AUTONOMOUS_TEAM_STATE_DIR="$TMP/state" AUTONOMOUS_FLEET_STATE_DIR="$TMP/fleet" \
      STATS_DB_PATH="$TMP/stats.duckdb" \
      bash "$PROJ/scripts/subagent-stop-hook.sh" < "$TMP/$1.payload" >/dev/null 2>&1 )
}

breaker() { AUTONOMOUS_TEAM_STATE_DIR="$TMP/state" python3 "$PROJ/fx_engine/circuit_breaker.py" status "$1" 2>/dev/null; }
spends() { grep -cE -- "--discussion $1( |\$)" "$TMP/spend.log" 2>/dev/null; }

echo "fail, resumed, done"
A="a$RUN"
turn "$A" executor 5 fail; deliver "$A"
is "the fail is counted" 1 "$(breaker 5)"
turn "$A" executor 5 done; deliver "$A"
is "the resumed agent's done resets the breaker" 0 "$(breaker 5)"
is "both results reach the budget record" 2 "$(spends 5)"
is "the second records only its own tokens" 1 \
  "$(grep -E -- "--discussion 5( |\$)" "$TMP/spend.log" | grep -- "--verdict done" | grep -c -- "--input-tokens 100 --output-tokens 10 ")"

echo "the same stop delivered twice"
B="b$RUN"
turn "$B" executor 6 fail; deliver "$B"; deliver "$B"
is "the fail counts once" 1 "$(breaker 6)"
is "and is recorded once" 1 "$(spends 6)"

echo "fail, resumed, the same fail again"
C="c$RUN"
turn "$C" executor 7 fail; deliver "$C"
turn "$C" executor 7 fail; deliver "$C"
is "two fails are counted" 2 "$(breaker 7)"
deliver "$C"
is "a repeat of the second adds nothing" 2 "$(breaker 7)"

echo "a reviewer resumed after needs-fix passes"
D="d$RUN"
turn "$D" code-reviewer 8 needs-fix 41; deliver "$D"
: > "$TMP/gh.log"
turn "$D" code-reviewer 8 pass 41; deliver "$D"
is "the pass label is asked for" yes "$(grep -q 'code-review-passed' "$TMP/gh.log" && echo yes || echo no)"

echo "resumed and stopped without a report"
E="e$RUN"
turn "$E" executor 9 fail; deliver "$E"
: > "$TMP/teamlog.log"
turn "$E" executor 9 -; deliver "$E"
is "the breaker keeps the fail" 1 "$(breaker 9)"
is "the last verdict is kept" fail \
  "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["verdict"])' \
     "$PROJ/.autonomous-team/hook-events/done/agent-$E.stops.json" 2>/dev/null)"
is "no result line for the team log" 0 "$(grep -c 'executor: unknown' "$TMP/teamlog.log")"
is "its tokens are counted once" 1 \
  "$(grep -- "--verdict unknown" "$TMP/spend.log" 2>/dev/null | grep -c -- "--input-tokens 100 ")"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
