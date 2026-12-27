#!/usr/bin/env bash
# tests/test_install_finished_agent.sh -- in an installed project, in both
# layouts: an agent works in a linked worktree, the installed stop hook runs, and
# the installed spawn-agent.sh is asked for the same file.
# Run: bash tests/test_install_finished_agent.sh [1|2 ...]
# No network and no Claude: gh is a stand-in that fails.
set -uo pipefail
export FX_SKIP_MEMORY_SEED=1 BOOTSTRAP_SKIP_TEAMLOG=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
LAYOUTS=("$@")
[ $# -eq 0 ] && LAYOUTS=(1 2)
T="$(readlink -f "$(mktemp -d)")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/tmp" "$T/home"
for name in gh claude tmux systemctl crontab; do
  printf '#!/bin/sh\nexit 1\n' >"$T/bin/$name"
  chmod +x "$T/bin/$name"
done
export HOME="$T/home" PATH="$T/bin:$PATH" TMPDIR="$T/tmp" GIT_CEILING_DIRECTORIES="$T"
export CLAUDE_BIN="$T/bin/claude"
unset LOOP_BOOTSTRAP_LAYOUT FX_LAYOUT FX_PROJECT_ROOT FX_ENGINE_DIR AUTONOMOUS_TEAM_REPO AUTONOMOUS_TEAM_STATE_DIR

pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "  PASS: $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL: $1"; echo "$2" | tail -12 | sed 's/^/        /'; }
says() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "$2" ;; esac; }
silent() { case "$2" in *"$3"*) bad "$1" "$2" ;; *) ok "$1" ;; esac; }
commit() { git -C "$1" -c user.name=ci -c user.email=ci@example.invalid commit -q -m "$2"; }

for L in "${LAYOUTS[@]}"; do
  echo "=== layout $L ==="
  P="$T/l$L"
  # its own state folder, recorded as this project's, as coldstart leaves it
  export AUTONOMOUS_TEAM_STATE_DIR="$T/state$L"
  mkdir -p "$AUTONOMOUS_TEAM_STATE_DIR"
  printf '%s\n' "$P" >"$AUTONOMOUS_TEAM_STATE_DIR/owner-project"
  git init -q -b main "$P"
  echo '# my project' >"$P/CLAUDE.md"
  git -C "$P" add -A && commit "$P" base
  if ! bash "$ROOT/loop-bootstrap/bootstrap.sh" --repo acme/widget --layout "$L" "$P" >"$T/boot$L.log" 2>&1; then
    bad "the install works" "$(cat "$T/boot$L.log")"
    continue
  fi
  if [ "$L" = 2 ]; then ENG="$P/.fulcrumaxe/engine"; else ENG="$P"; fi
  git -C "$P" add -A && commit "$P" engine
  git init -q --bare "$T/remote$L.git"
  git -C "$P" remote add origin "$T/remote$L.git"
  git -C "$P" push -q origin main

  id="abc${L}23"
  WT="$P/.claude/worktrees/agent-$id"
  git -C "$P" worktree add -q -b "work-$L" "$WT" main
  echo "the agent's work" >"$WT/feature.txt"
  git -C "$WT" add feature.txt && commit "$WT" feature

  stop() { # <agent id>: the installed stop hook, for an agent that worked in $WT
    mkdir -p "$T/session$L/tasks"
    printf '{"type":"user","cwd":"%s"}\n' "$WT" >"$T/session$L/tasks/$1.jsonl"
    printf '{"session_id":"s%s","transcript_path":"%s","agent_id":"%s","agent_type":"executor","last_assistant_message":"done"}' \
      "$L" "$T/session$L/main.jsonl" "$1" |
      (cd "$P" && CLAUDE_PROJECT_DIR="$P" bash "$ENG/scripts/subagent-stop-hook.sh") >"$T/stop$L.log" 2>&1
  }
  spawn() { # the installed spawn check, for the file the agent changed
    (cd "$P" && SPAWN_AGENT_ALLOW_NO_SPEC=1 OVERRIDE_CAP=1 timeout 120 bash "$ENG/scripts/spawn-agent.sh" \
      --role executor --discussion 1 --task-prompt "test" --touchpoints feature.txt 2>&1)
  }

  out="$(spawn)"
  says "while the agent works, its file is refused" "$out" "CONFLICT"
  says "and the answer is to wait" "$out" "wait for it to finish"
  silent "with no release command" "$out" " release "

  stop "other$L"
  out="$(spawn)"
  says "another agent that stops in the worktree releases nothing" "$out" "wait for it to finish"

  stop "$id"
  out="$(spawn)"
  says "stopped with an unpushed commit: still refused" "$out" "1 commit not pushed"
  says "and now a person can release it" "$out" "worktree-claims.sh release "

  git -C "$WT" push -q origin "work-$L"
  out="$(spawn)"
  silent "stopped with everything pushed: the file is free" "$out" "CONFLICT"

  rm "$WT/feature.txt"
  out="$(spawn)"
  says "resumed, having only deleted the file: refused again" "$out" "CONFLICT"
done

echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
