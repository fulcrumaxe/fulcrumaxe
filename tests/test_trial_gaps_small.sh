#!/usr/bin/env bash
# tests/test_trial_gaps_small.sh — two faults met on a first real run:
#   - a backtick in a comment inside an unquoted heredoc of post-merge-hook.sh ran
#     as a command ("by-discussion: command not found");
#   - spawn-agent.sh, asked for a review role with no --pr, stopped inside the
#     prompt builder with a message that did not name the missing option.
#
# The spawn script runs from a throwaway copy of the engine; GitHub and the
# pre-spawn check are stand-ins. No Claude CLI is involved.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0
FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "  FAIL: $1"; printf '%s\n' "${2:-}" | tail -n 8; FAIL=$((FAIL + 1)); }

# Every unquoted heredoc is expanded by the shell, comments and all.
found="$(python3 - "$REPO_ROOT/scripts/post-merge-hook.sh" <<'PY'
import re, sys
end = None
for n, line in enumerate(open(sys.argv[1], encoding="utf-8"), 1):
    if end is None:
        m = re.search(r"<<-?([A-Za-z_]\w*)\s*$", line)
        if m and not line.lstrip().startswith("#"):
            end = m.group(1)
    elif line.strip() == end:
        end = None
    elif re.search(r"(?<!\\)`", line):
        print(f"line {n}: {line.strip()}")
PY
)"
if [[ -z "$found" ]]; then ok "no backtick runs inside a heredoc of post-merge-hook.sh"
else no "no backtick runs inside a heredoc of post-merge-hook.sh" "$found"; fi

P="$WORK/project"
mkdir -p "$P/.autonomous-team" "$WORK/bin" "$WORK/home" "$WORK/state" "$WORK/fleet"
cp -r "$REPO_ROOT/scripts" "$REPO_ROOT/fx_engine" "$P/"
git init -q "$P"
printf '{"repo": "acme/plans"}\n' >"$P/.autonomous-team/config.json"
printf '{"repo": "acme/plans"}\n' >"$P/.autonomous-team/project.json"
for name in claude gh tmux systemctl crontab; do
  printf '#!/bin/sh\nexit 97\n' >"$WORK/bin/$name"
  chmod +x "$WORK/bin/$name"
done
# If the spawn script gets as far as the pre-spawn check, the check says so.
printf '#!/usr/bin/env bash\ntouch "%s/checked"\nexit 1\n' "$WORK" >"$P/scripts/pre-spawn-check.sh"
chmod +x "$P/scripts/pre-spawn-check.sh"
printf '# no token in this test\n' >"$P/scripts/lib/gh-token.sh"

export HOME="$WORK/home" PATH="$WORK/bin:$PATH" CLAUDE_BIN=/bin/false
export AUTONOMOUS_TEAM_STATE_DIR="$WORK/state" AUTONOMOUS_FLEET_STATE_DIR="$WORK/fleet"
unset FX_ENGINE_DIR FX_PROJECT_ROOT FX_LAYOUT ROUTE_VIA_DISPATCHER

for role in code-reviewer fx-acceptance-tester security-reviewer; do
  rm -f "$WORK/checked"
  out="$(cd "$P" && OVERRIDE_CAP=1 timeout 60 bash "$P/scripts/spawn-agent.sh" --role "$role" --task-prompt t 2>&1)"
  rc=$?
  if [[ $rc -ne 0 && "$out" == *"add --pr <N>"* && ! -e "$WORK/checked" ]]; then
    ok "$role without --pr is stopped, told the option, before anything is registered"
  else
    no "$role without --pr is stopped, told the option, before anything is registered" "$out"
  fi
done
rm -f "$WORK/checked"
(cd "$P" && OVERRIDE_CAP=1 timeout 60 bash "$P/scripts/spawn-agent.sh" --role researcher --task-prompt t >/dev/null 2>&1)
if [[ -e "$WORK/checked" ]]; then ok "a role with no pull request needs no --pr"
else no "a role with no pull request needs no --pr"; fi

echo "passed $PASS, failed $FAIL"
[[ $FAIL -eq 0 ]]
