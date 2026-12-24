#!/usr/bin/env bash
# tests/test_day_walk.sh -- install into a scratch repo and walk a first day with
# the INSTALLED scripts, in both layouts: coldstart, start-the-day, the hooks,
# preflight, gate 1, the merge wrapper, update and uninstall.
#
#   bash tests/test_day_walk.sh        # both layouts
#   bash tests/test_day_walk.sh 2      # one layout
#
# No network and no Claude: gh is a stub that knows one fake repo, `claude`
# fails loudly and fails the run if anything starts it, and ps/pkill are stubbed
# so the morning sweeps cannot touch this machine's processes.
#
# Steps that do not work yet are listed in tests/day_walk.known as
# `<layout> <step> <reason>`. A listed step must fail and an unlisted one must
# pass, so the list only shrinks and the two layouts are compared step by step.
set -uo pipefail
# Nothing from the caller's environment may point a step outside the scratch folder.
unset ${!AUTONOMOUS_@} ${!FX_@} ${!XDG_@} ${!COLDSTART_@} CLAUDE_CONFIG_DIR
export FX_SKIP_MEMORY_SEED=1 BOOTSTRAP_SKIP_TEAMLOG=1 PYTHONDONTWRITEBYTECODE=1

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
KNOWN="$SRC/tests/day_walk.known"
LAYOUTS=("$@"); [ $# -eq 0 ] && LAYOUTS=(1 2)
WORK="$(readlink -f "$(mktemp -d)")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/tmp" "$WORK/home"
export HOME="$WORK/home"
unset LOOP_BOOTSTRAP_LAYOUT CLAUDE_PROJECT_DIR GH_TOKEN GITHUB_TOKEN
export TMPDIR="$WORK/tmp" GH_CONFIG_DIR="$WORK/ghcfg" PATH="$WORK/bin:$PATH" STUB_LOG="$WORK"
export GIT_AUTHOR_NAME=ci GIT_AUTHOR_EMAIL=ci@example.invalid GIT_COMMITTER_NAME=ci GIT_COMMITTER_EMAIL=ci@example.invalid

SLUG="acme/widget"

cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
A="$*"
case "$A" in
  "auth status"*) echo "Logged in to github.com account example-bot" ;;
  "auth token"*) echo faketoken ;;
  "api user"*) if [[ "$A" == *jq* ]]; then echo example-bot; else echo '{"login":"example-bot"}'; fi ;;
  *"compare/"*) echo 0 ;;
  "api repos/acme/widget --jq .full_name") echo acme/widget ;;
  *graphql*) echo '{"data":{"repository":{"hasDiscussionsEnabled":true,"discussions":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}' ;;
  "api -X PATCH"*) echo '{}' ;;
  *"check-runs"*)
    printf '['; sep=''
    for n in tui dashboard ts-backend 'backend (import-smoke)' 'preflight (always-on gates)' \
      'publish denylist' 'PR link policy' 'PR mutation evidence' 'bootstrap-suite (loop-bootstrap)' \
      'install-layouts (both layouts)' 'open-source export audit'; do
      printf '%s{"name":"%s","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"html_url":""}' "$sep" "$n"
      sep=,
    done
    printf ']' ;;
  *timeline*) echo '{}' ;;
  "label "*) ;;
  "issue list"*|"pr list"*) echo '[]' ;;
  *"--json headRefOid"*) echo "${STUB_SHA:-}" ;;
  *"--json body"*) printf 'Gate 1: PASS\nGate 2: PASS\nCloses D#4200\n' ;;
  *"--json labels"*) echo "code-review-passed" ;;
  *"--json headRefName"*) echo add-thing ;;
  *"--json mergeable"*) echo "MERGEABLE|CLEAN" ;;
  *"--json baseRefName"*) echo main ;;
  *"--json baseRefOid"*) printf '%s\tmain\n' "$(git --git-dir="$STUB_ORIGIN" rev-parse main)" ;;
  "repo view"*defaultBranchRef*) echo main ;;
  "api repos/acme/widget/branches/main"*) git --git-dir="$STUB_ORIGIN" rev-parse main ;;
  *"--json files,changedFiles"*) echo '{"files":[],"changedFiles":0}' ;;
  "pr diff"*) echo README.md ;;
  "pr merge"*) echo "$A" >> "$STUB_LOG/merged" ;;
  *) echo "gh stub: unhandled: $A" >&2; exit 1 ;;
esac
EOF
printf '#!/bin/sh\n[ "$1" = mcp ] || echo "claude $*" >> "$STUB_LOG/claude-calls"\nexit 97\n' > "$WORK/bin/claude"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/ps"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/pkill"
# The project's origin is a GitHub ssh address, served by a local bare repository.
cat > "$WORK/bin/ssh-stub" <<'EOF'
#!/usr/bin/env bash
cmd="${!#}"
exec "${cmd%% *}" "$STUB_ORIGIN"
EOF
chmod +x "$WORK"/bin/*
export GIT_SSH_COMMAND="$WORK/bin/ssh-stub" GIT_SSH_VARIANT=simple

PASS=0; FAIL=0
P=""; E=""; L=""

# run a step and compare the outcome with the known list
step() {
  local name="$1" rc=0; shift
  ( cd "$P" && "$@" ) >"$WORK/step.log" 2>&1 </dev/null || rc=$?
  [ -n "${DAY_WALK_LOG_DIR:-}" ] && cp "$WORK/step.log" "$DAY_WALK_LOG_DIR/$L-$name.log"
  if grep -q "^$L $name " "$KNOWN"; then
    if [ "$rc" -ne 0 ]; then PASS=$((PASS + 1)); echo "  KNOWN: $name"
    else FAIL=$((FAIL + 1)); echo "  FAIL: $name works now: remove '$L $name' from tests/day_walk.known"; fi
  elif [ "$rc" -eq 0 ]; then PASS=$((PASS + 1)); echo "  PASS: $name"
  else FAIL=$((FAIL + 1)); echo "  FAIL: $name (exit $rc)"; tail -20 "$WORK/step.log" | sed 's/^/        /'; fi
}

# Files the engine folder holds, caches aside: nothing in a day may add to them
# in layout 2, where that folder is the engine's and not the project.
engine_files() { (cd "$E" && find . \( -name __pycache__ -o -name .venv -o -name .git \) -prune -o -type f -print | LC_ALL=C sort); }
engine_untouched() { diff <(cat "$WORK/engine.before") <(engine_files); }

coldstart() { COLDSTART_STATE_ROOT="$HOME" bash "$E/scripts/coldstart.sh" --path "$P" --name widget --mode existing; }
set_owner() {
  python3 - "$P/.autonomous-team/config.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d.update(boss_github_username="example-owner", bot_account="example-bot")
# The project declares its tests; without any, Gate 1 lets nothing merge.
d["tests"] = {"command": ["true"]}
json.dump(d, open(sys.argv[1], "w"), indent=2)
PY
}
coldstart_wiring() { set_owner && coldstart; }
# The project's settings must carry the sandbox hook for every tool it guards.
guard_registered() {
  python3 - "$P/.claude/settings.json" <<'PY'
import json, sys
have = {e.get("matcher") for e in json.load(open(sys.argv[1]))["hooks"]["PreToolUse"]
        for h in e.get("hooks", []) if "hooks/sandbox.py" in h.get("command", "")}
missing = {"Bash", "Edit", "Write", "Agent", "EnterWorktree"} - have
sys.exit("sandbox hook missing for: " + ", ".join(sorted(missing)) if missing else 0)
PY
}
# A sub-agent (its cwd is under .claude/worktrees/) may not spawn or merge.
guard_refuses() {
  local wt="$P/.claude/worktrees/agent-walk" rc payload
  mkdir -p "$wt"
  for payload in '"tool_name":"Agent","tool_input":{"prompt":"x","subagent_type":"executor"}' \
                 '"tool_name":"Bash","tool_input":{"command":"gh pr merge 1 --squash"}'; do
    rc=0
    printf '{%s,"cwd":"%s","session_id":"s"}' "$payload" "$wt" \
      | (cd "$wt" && CLAUDE_PROJECT_DIR="$P" python3 "$E/hooks/sandbox.py") || rc=$?
    [ "$rc" -eq 2 ] || { echo "not refused (exit $rc): $payload"; rmdir "$wt"; return 1; }
  done
  rmdir "$wt"
}
start_the_day() {
  local out
  out="$(bash "$E/scripts/start-the-day.sh" --no-sweeps 2>&1)" || { echo "$out"; return 1; }
  echo "$out"
  ! grep -qE 'setup-state-dir failed|No PLAN-\*\.md file found|duckdb read failed' <<<"$out" && { [ "$L" = 1 ] || engine_untouched; }
}
preflight() { bash "$E/scripts/preflight-full.sh"; }
# A pull request head: a clone of the project with one change committed.
gate1() {
  local head
  git clone -q "$P" "$WORK/head$L" || return 1
  printf 'change\n' >> "$WORK/head$L/README.md"
  git -C "$WORK/head$L" commit -q -am change || return 1
  head="$(git -C "$WORK/head$L" rev-parse HEAD)"
  echo "$head" > "$WORK/sha$L"
  STUB_SHA="$head" bash "$E/scripts/gate1-invoke.sh" --pr 77 --tree "$WORK/head$L" --pr-head-sha "$head"
}
merge() {
  rm -f "$WORK/merged"
  STUB_SHA="$(cat "$WORK/sha$L")" AUTONOMOUS_TEAM_LOG_FILE="$WORK/team$L.log" MERGE_AND_HOOK_LOG_DIR="$WORK" \
    CI_STATUS_TEST_MODE=1 CI_KILL_SWITCH_OVERRIDE=HTTP_404 CI_ENGINE_REPOS_EXTRA="$SLUG" \
    CI_STATUS_TEST_AUDIT_FILE="$WORK/audit$L.jsonl" CI_MERGE_PROBE_ATTEMPTS=1 CI_MERGE_PROBE_INTERVAL=0 CI_MAX_WAIT_SECONDS=15 \
    PR_DEPENDENTS_TEST_MODE=1 PR_DEP_HEADREF_77=add-thing PR_DEP_OPEN_LIST_JSON='[]' \
    PR_PLANE_RESOLVE_OVERRIDE_NAME=discussion PR_PLANE_RESOLVE_OVERRIDE_REPO="$SLUG" \
    bash "$E/scripts/merge-and-hook.sh" --pr 77 && test -s "$WORK/merged"
}
update_check() {
  local rc=0
  bash "$E/scripts/update-check.sh" || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 10 ]
}
update_preview() {
  local rc=0
  bash "$E/scripts/update-apply.sh" --engine-root "$SRC" --dry-run || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 10 ]
}
uninstall_preview() {
  local rc=0
  bash "$E/scripts/uninstall-engine.sh" --engine-root "$SRC" || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 10 ]
}

for L in "${LAYOUTS[@]}"; do
  echo "=== layout $L ==="
  P="$WORK/l$L"; export HOME="$WORK/home$L"; mkdir -p "$P" "$HOME"
  if [ "$L" = 2 ]; then E="$P/.fulcrumaxe/engine"; else E="$P"; fi
  git init -q -b main "$P"
  printf '# my project\n' > "$P/README.md"
  git -C "$P" add -A && git -C "$P" commit -q -m base
  if ! bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout "$L" "$P" >"$WORK/boot$L.log" 2>&1; then
    FAIL=$((FAIL + 1)); echo "  FAIL: install"; tail -25 "$WORK/boot$L.log"; continue
  fi
  # Dependencies are CI's job, not this walk's: give coldstart a venv to find.
  mkdir -p "$E/.venv/bin" && ln -s "$(command -v python3)" "$E/.venv/bin/python3"
  export STUB_ORIGIN="$WORK/origin$L.git"
  git init -q --bare "$STUB_ORIGIN"
  git -C "$P" add -A && git -C "$P" commit -q -m "install the engine"
  git -C "$P" remote add origin "git@github.com:$SLUG.git"
  git -C "$P" push -q origin main
  engine_files > "$WORK/engine.before"

  step coldstart-fresh coldstart
  step coldstart-wiring coldstart_wiring
  step guard-registered guard_registered
  step guard-refuses guard_refuses
  [ "$L" = 2 ] && step coldstart-engine-untouched engine_untouched
  git -C "$P" add -A && git -C "$P" commit -q -m coldstart && git -C "$P" push -q origin main
  engine_files > "$WORK/engine.before"   # later steps report their own writes only
  step start-the-day start_the_day
  step preflight preflight
  step gate1 gate1
  step merge merge
  # Only layout 2 has an engine folder that must stay as installed.
  [ "$L" = 2 ] && step merge-engine-untouched engine_untouched
  step update-check update_check
  step update-preview update_preview
  step uninstall-preview uninstall_preview
done

if [ -s "$WORK/claude-calls" ]; then
  FAIL=$((FAIL + 1)); echo "  FAIL: something started claude:"; head -5 "$WORK/claude-calls"
fi
echo ""
echo "day walk: $PASS as expected, $FAIL not"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]
