#!/usr/bin/env bash
# tests/test_agent_signoff.sh: in an installed two-repository project every
# finished agent gives its fleet slot back, whatever became of its prompt.
# Real spawn-agent.sh and the real stop hook; local repositories, gh stand-in.
set -uo pipefail

ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
OUT=""
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); printf '%s\n' "$OUT" | tail -n 20; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/root" "$T/bin" "$T/repo" "$T/tmp" "$T/fleet"
cp "$ENGINE/tests/fixtures/gh_two_repo.py" "$T/bin/gh"
cat >"$T/bin/ssh-stub" <<'STUB'
#!/usr/bin/env bash
cmd="${!#}"
path="${cmd#* }"
path="${path//\'/}"
exec "${cmd%% *}" "$SSH_REPOS/${path##*/}"
STUB
for n in claude tmux systemctl crontab bun npm; do printf '#!/bin/sh\nexit 1\n' >"$T/bin/$n"; done
for n in ps ss; do printf '#!/bin/sh\nexit 0\n' >"$T/bin/$n"; done
printf '#!/bin/sh\nexit 7\n' >"$T/bin/curl"
for n in pkill pgrep; do printf '#!/bin/sh\nexit 1\n' >"$T/bin/$n"; done
chmod +x "$T/bin/"*
export HOME="$T/home" TMPDIR="$T/tmp" PATH="$T/bin:$PATH" CLAUDE_BIN=/bin/false
export COLDSTART_STATE_ROOT="$T/root" SSH_REPOS="$T" GH_STATE="$T/gh.json" GH_CONFIG_DIR="$T/ghcfg"
export GIT_ALLOW_PROTOCOL=ssh:file GIT_CONFIG_NOSYSTEM=1 GIT_SSH_COMMAND="$T/bin/ssh-stub" GIT_SSH_VARIANT=simple
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export FX_SKIP_MEMORY_SEED=1 BOOTSTRAP_SKIP_TEAMLOG=1 PYTHONDONTWRITEBYTECODE=1
# One session (this shell) and a fleet folder of the test's own.
export CLAUDE_PID=$$ AUTONOMOUS_FLEET_STATE_DIR="$T/fleet"
unset AUTONOMOUS_TEAM_STATE_DIR AUTONOMOUS_TEAM_REPO AUTONOMOUS_TEAM_REPO_ROOT FX_PROJECT_ROOT FX_LAYOUT FX_ENGINE_DIR

P="$T/repo"
git -C "$T" init -q --bare code.git
git -C "$T" init -q --bare plans.git
git -C "$T/code.git" symbolic-ref HEAD refs/heads/main
git -C "$T/plans.git" symbolic-ref HEAD refs/heads/main
git -C "$P" init -q -b main
echo app >"$P/app.txt"
git -C "$P" add -A
git -C "$P" commit -qm base
git -C "$P" remote add origin git@github.com:acme/plans.git
git -C "$P" push -q "$T/code.git" HEAD:refs/heads/main

mkdir -p "$T/eng/.venv/bin" && ln -s "$(command -v python3)" "$T/eng/.venv/bin/python3"
for d in .claude scripts loop-bootstrap fx_engine hooks agents commands open-source engine schemas templates; do
  [[ -e "$ENGINE/$d" ]] && cp -r "$ENGINE/$d" "$T/eng/$d"
done
cp "$ENGINE/requirements.txt" "$T/eng/" 2>/dev/null || true
OUT="$(cd "$P" && COLDSTART_STATE_ROOT="$T/root" timeout 300 bash "$T/eng/scripts/coldstart-unified.sh" \
  --repo acme/plans --path "$P" --name proj --mode existing --code-repo acme/code --code-default-branch main \
  </dev/null 2>&1)"
E="$P/.fulcrumaxe/engine"
if [[ ! -f "$E/scripts/spawn-agent.sh" ]]; then
  no "the two-repository install finishes"
  echo "Results: $PASS passed, $FAIL failed"
  exit 1
fi
mkdir -p "$E/.venv/bin" && ln -sfn "$(command -v python3)" "$E/.venv/bin/python3"

spawn() { # <role> [extra spawn-agent args]
  local role="$1"
  shift
  OUT="$(cd "$P" && SPAWN_AGENT_ALLOW_NO_SPEC=1 timeout 200 bash "$E/scripts/spawn-agent.sh" --role "$role" \
    --discussion 1 --task-prompt "do the thing" "$@" </dev/null 2>&1)"
  RC=$?
}
stop() { # <role> <agent id> [where it stops]: what Claude Code sends; no transcript, no report
  local at="${3:-$P}"
  OUT="$(cd "$at" && printf '{"hook_event_name":"SubagentStop","session_id":"s1","agent_id":"%s","agent_type":"fx-%s","transcript_path":"%s/none.jsonl","cwd":"%s","last_assistant_message":"done"}' \
    "$2" "$1" "$T" "$at" | timeout 200 bash "$E/scripts/subagent-stop-hook.sh" 2>&1)"
}
slots() { (cd "$P" && PYTHONPATH="$E" python3 -m fx_engine.fleet.concurrency count_fleet_capped); }
expect() { # <count> <what>
  local have
  have="$(slots)"
  if [[ "$have" == "$1" ]]; then ok "$2"; else no "$2 (registered: $have, expected $1)"; fi
}

# A pull request for the reviewing roles.
echo two >"$P/two.txt"
git -C "$P" add two.txt
git -C "$P" commit -qm two
git -C "$P" push -q "$T/code.git" HEAD:refs/pull/1/head
printf '{"prs":{"1":{"title":"Two","head":"fx/two","baseoid":"%s","state":"OPEN","labels":[],"body":"Closes D#1"}}}' \
  "$(git -C "$T/code.git" rev-parse main)" >"$GH_STATE"

n=0
for role in project-manager executor code-reviewer security-reviewer acceptance-tester; do
  n=$((n + 1))
  case "$role" in
    project-manager | executor) spawn "$role" ;;
    *) spawn "$role" --pr 1 ;;
  esac
  expect 1 "$role registers when spawned"
  stop "$role" "a$n"
  expect 0 "$role is signed off when it stops, without its prompt"
done

spawn code-reviewer --pr 1
sleep 1 # the event id carries the second
spawn code-reviewer --pr 1
expect 2 "two reviewers at once are both counted"
stop code-reviewer r1
expect 1 "one stops: the other is still counted"
stop code-reviewer r1
expect 1 "the same agent stopping again releases nothing more"
stop code-reviewer r2
expect 0 "the second one stops: none left"

# An agent with a worktree of its own stops inside it. The install is committed, so
# that worktree holds a second copy of the engine.
git -C "$P" add -A
git -C "$P" commit -qm install
W="$P/.claude/worktrees/w1"
git -C "$P" worktree add -q --detach "$W"
if [[ -f "$W/.fulcrumaxe/engine/scripts/subagent-stop-hook.sh" ]]; then ok "the worktree holds the committed engine"; else no "the worktree holds the committed engine"; fi
spawn security-reviewer --pr 1 # not the project manager: it may not be spawned twice within 120 s
expect 1 "security-reviewer registers when spawned again"
stop security-reviewer w1 "$W"
expect 0 "an agent that stops inside its own worktree is signed off"

count() { (cd "$P" && PYTHONPATH="$E" python3 -m fx_engine.fleet.concurrency count_project_capped "$1" 2>/dev/null); }
if [[ "$(count plans)" == "0" ]]; then ok "this project with no agents counts 0"; else no "this project with no agents counts 0"; fi
if count repo >/dev/null; then no "a name the engine does not use is refused"; else ok "a name the engine does not use is refused"; fi

# A spawn that fails after the check registered it (its prompt cannot be built).
printf '\n{{no_such_value}}\n' >>"$E/fx_engine/spawn_templates/technical-architect.tmpl"
spawn technical-architect
if [[ $RC -ne 0 ]]; then ok "a spawn that cannot be built fails"; else no "a spawn that cannot be built fails"; fi
expect 0 "and leaves no slot behind"

# The phased merge step runs the gate itself only on a clean, empty answer.
block="$(sed -n '/_TWO_REPO_RC=0$/,/^ *fi$/p' "$ENGINE/scripts/loop-phased-step5.sh")"
by_hand() { # <what two_repo_gate.py prints> <its exit code>
  OUT="$(ANSWER="$1" CODE="$2" bash -c 'set -euo pipefail
    python3() { printf "%s" "$ANSWER"; return "$CODE"; }
    _GATE1_BY_HAND=""; SCRIPT_DIR=x; PR_NUM=1; GATE1_RECEIPT_LINE=""
    eval "$1"
    echo "by-hand=$_GATE1_BY_HAND"' _ "$block" 2>&1)"
}
by_hand "" 0
if [[ "$OUT" == "by-hand=" ]]; then ok "one repository: the loop runs the gate"; else no "one repository: the loop runs the gate"; fi
by_hand yes 0
if [[ "$OUT" == *by-hand=1 ]]; then ok "two repositories: the loop does not"; else no "two repositories: the loop does not"; fi
by_hand "" 2
if [[ "$OUT" == *"not run"*by-hand=1 ]]; then ok "no clear answer: the loop does not, and says so"; else no "no clear answer: the loop does not, and says so"; fi

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
