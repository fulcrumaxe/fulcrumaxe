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
# A step checks what its script did, not only the exit status, and each one is
# first run with that script replaced by one that does nothing: it must fail.
# (curl is unreachable and pgrep, ss and systemctl are stubbed too.)
#
# Steps that do not work yet are listed in tests/day_walk.known as
# `<layout> <step> <reason> :: <text the failure prints>`. A listed step must
# fail with that text, an unlisted one must pass, and an entry for a step that
# does not exist is an error, so the list only shrinks and the two layouts are
# compared step by step.
#
# Not walked yet: the interview, the hook commands as settings.json registers
# them, spawning with a real builder worktree, preflight-fast, the after-agent
# hook, the sweeps, a real update and uninstall, two projects side by side.
set -uo pipefail
# Nothing from the caller's environment may point a step outside the scratch folder.
unset ${!AUTONOMOUS_@} ${!FX_@} ${!XDG_@} ${!COLDSTART_@} CLAUDE_CONFIG_DIR
export FX_SKIP_MEMORY_SEED=1 BOOTSTRAP_SKIP_TEAMLOG=1 PYTHONDONTWRITEBYTECODE=1
export FX_START_DAY_FULL=1 # these checks read the whole day, not the morning report

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
KNOWN="$SRC/tests/day_walk.known"
LAYOUTS=("$@"); [ $# -eq 0 ] && LAYOUTS=(1 2)
WORK="$(readlink -f "$(mktemp -d)")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/tmp" "$WORK/home"
export HOME="$WORK/home"
unset LOOP_BOOTSTRAP_LAYOUT CLAUDE_PROJECT_DIR GH_TOKEN GITHUB_TOKEN \
  GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
export TMPDIR="$WORK/tmp" GH_CONFIG_DIR="$WORK/ghcfg" PATH="$WORK/bin:$PATH" STUB_LOG="$WORK"
export GIT_AUTHOR_NAME=ci GIT_AUTHOR_EMAIL=ci@example.invalid GIT_COMMITTER_NAME=ci GIT_COMMITTER_EMAIL=ci@example.invalid

SLUG="acme/widget"

cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
# fx-test-gh
A="$*"
case "$A" in
  "auth status"*) echo "Logged in to github.com account example-bot" ;;
  "auth token"*) echo faketoken ;;
  "api user"*) if [[ "$A" == *jq* ]]; then echo example-bot; else echo '{"login":"example-bot"}'; fi ;;
  *"compare/"*) echo "${STUB_BEHIND:-0}" ;;
  "api repos/acme/widget --jq .full_name") echo acme/widget ;;
  # One Discussion, for the builder step: a maintainer let it in with the label.
  *graphql*"discussion(number"*"--jq .data.repository.discussion") printf '%s\n' '{"body":"<!-- STATUS:SPEC_READY -->\n## Spec\nplanned_prs: 1\nwalk task","comments":{"pageInfo":{"hasNextPage":false},"nodes":[]}}' ;;
  *graphql*"discussion(number"*) echo '{"data":{"repository":{"discussion":{"id":"D_1","number":1,"title":"walk","body":"<!-- STATUS:SPEC_READY -->\n## Spec\nplanned_prs: 1\nwalk task","author":{"__typename":"User","login":"example-owner","id":"U_1"},"labels":{"nodes":[{"name":"intake-approved"}]},"lastEditedAt":null,"editor":null,"userContentEdits":{"totalCount":0,"nodes":[]},"comments":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}}' ;;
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
  *timeline*) printf '2026-01-01T00:00:00Z\tlabeled\tcode-review-passed\t1\n' ;;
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
  *"/pulls/"*"/files"*'"F:"'*) echo F:README.md ;;
  "pr merge"*) echo "$A" >> "$STUB_LOG/merged" ;;
  *) echo "gh stub: unhandled: $A" >&2; exit 1 ;;
esac
EOF
printf '#!/bin/sh\n[ "$1" = mcp ] || echo "claude $*" >> "$STUB_LOG/claude-calls"\nexit 97\n' > "$WORK/bin/claude"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/ps"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/pkill"
# Nothing leaves the machine, and nothing looks at its processes or services.
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/pgrep"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/systemctl"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/ss"
printf '#!/bin/sh\nexit 7\n' > "$WORK/bin/curl"
# The project's origin is a GitHub ssh address, served by a local bare repository.
cat > "$WORK/bin/ssh-stub" <<'EOF'
#!/usr/bin/env bash
cmd="${!#}"
exec "${cmd%% *}" "$STUB_ORIGIN"
EOF
chmod +x "$WORK"/bin/*
export GIT_SSH_COMMAND="$WORK/bin/ssh-stub" GIT_SSH_VARIANT=simple

PASS=0; FAIL=0; RAN=""
P=""; E=""; L=""

# step <name> <script behind it, or -> <command...>
step() {
  local name="$1" script="$2" rc=0 hollow=0 entry expected; shift 2
  RAN="$RAN|$L $name|"
  # A script the install did not deliver has nothing to empty; its step has to fail.
  if [ "$script" != - ] && [ ! -f "$E/$script" ]; then
    if ( cd "$P" && "$@" ) >/dev/null 2>&1 </dev/null; then
      FAIL=$((FAIL + 1)); echo "  FAIL: $name passes although $script is not installed"; return
    fi
  elif [ "$script" != - ]; then
    cp -p "$E/$script" "$WORK/saved"
    case "$script" in
      *.py) echo 'raise SystemExit(0)' > "$E/$script" ;;
      *) printf '#!/usr/bin/env bash\nexit 0\n' > "$E/$script" ;;
    esac
    ( cd "$P" && "$@" ) >/dev/null 2>&1 </dev/null || hollow=$?
    cp -p "$WORK/saved" "$E/$script"
    if [ "$hollow" -eq 0 ]; then
      FAIL=$((FAIL + 1)); echo "  FAIL: $name passes even when $script does nothing"; return
    fi
  fi
  ( cd "$P" && "$@" ) >"$WORK/step.log" 2>&1 </dev/null || rc=$?
  [ -n "${DAY_WALK_LOG_DIR:-}" ] && cp "$WORK/step.log" "$DAY_WALK_LOG_DIR/$L-$name.log"
  entry="$(grep "^$L $name " "$KNOWN")"
  if [ -n "$entry" ]; then
    expected="${entry##* :: }"
    if [ "$rc" -eq 0 ]; then
      FAIL=$((FAIL + 1)); echo "  FAIL: $name works now: remove '$L $name' from tests/day_walk.known"
    elif [ "$expected" = "$entry" ] || ! grep -qF -- "$expected" "$WORK/step.log"; then
      FAIL=$((FAIL + 1)); echo "  FAIL: $name fails, but not with the listed text '$expected'"
      tail -20 "$WORK/step.log" | sed 's/^/        /'
    else PASS=$((PASS + 1)); echo "  KNOWN: $name"; fi
  elif [ "$rc" -eq 0 ]; then PASS=$((PASS + 1)); echo "  PASS: $name"
  else FAIL=$((FAIL + 1)); echo "  FAIL: $name (exit $rc)"; tail -20 "$WORK/step.log" | sed 's/^/        /'; fi
}

# run <command...>: show its output, keep it in $OUT, return its status.
OUT=""
run() { local rc=0; OUT="$("$@" 2>&1)" || rc=$?; printf '%s\n' "$OUT"; return "$rc"; }
said() { grep -qE -- "$1" <<<"$OUT" || { echo "the step did not say: $1"; return 1; }; }

# The prompt a builder gets, and the fresh worktree of the committed project it
# gets it in: every file and Python module the prompt names must be there.
spawn_builder() {
  local wt="$P/.claude/worktrees/agent-walk-build" bad=0
  run bash "$E/scripts/spawn-agent.sh" --role executor --discussion 1 --task-prompt "walk task" --isolation worktree || return 1
  said 'walk task' || return 1
  prompt_stops_in_main || return 1
  git -C "$P" worktree add -q --detach "$wt" HEAD || return 1
  prompt_paths_exist "$wt" <<<"$OUT" || bad=1
  git -C "$P" worktree remove --force "$wt"
  return "$bad"
}

# The limit on memory and the cap on agents live in one settings file: in the project's state
# folder when the engine is in .fulcrumaxe/, in the home folder when it is at the root.
fleet_home() { (cd "$1" && find . -printf '%p %s %T@\n' | LC_ALL=C sort && cat config.json); }
spawn_short_of_memory() {
  local conf want bad=0 state other="$HOME/.autonomous-fleet-state" before="" had_other="" real stub="$WORK/stubmem"
  local -a executor=(bash "$E/scripts/spawn-agent.sh" --role executor --discussion 1 --task-prompt "walk task" --isolation worktree)
  local -a manager=(bash "$E/scripts/spawn-agent.sh" --role project-manager --discussion 7 --task-prompt "walk task")
  state="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state_dir"])' "$P/.autonomous-team/project.json")" || return 1
  conf="$(cd "$P" && PYTHONPATH="$E" python3 -c 'from fx_engine.fleet.concurrency import FLEET_CONFIG_PATH as p; print(p)')" || return 1
  want="$other/config.json"; [ "$L" = 1 ] || want="$state/fleet/config.json"
  [[ "$conf" == "$want" && "$conf" == "$WORK"/* ]] || { echo "the fleet settings are $conf, not $want"; return 1; }
  if [ "$L" = 2 ]; then
    # Another team's settings in the home folder would refuse every spawn, if they were read.
    [ -e "$other" ] && had_other=1
    [ -z "$had_other" ] || mv "$other" "$other.walk" || return 1
    mkdir -p "$other" && printf '{"fleet_cap": 0, "min_free_memory_mb": 1000000000}\n' >"$other/config.json" || return 1
    before="$(fleet_home "$other")"
    run "${executor[@]}" || bad=1
  fi
  mkdir -p "${conf%/*}" || return 1
  [[ ! -e "$conf" ]] || cp "$conf" "$conf.walk" || return 1
  printf '{"min_free_memory_mb": 1000000000}\n' >"$conf"
  run "${executor[@]}" && bad=1
  said 'blocked_reason=low_memory' || bad=1
  # A project manager refused for memory can be started as soon as there is memory.
  run "${manager[@]}" && bad=1
  said 'blocked_reason=low_memory' || bad=1
  printf '{"min_free_memory_mb": 0}\n' >"$conf"
  run "${manager[@]}" || bad=1
  # The cap is read from the same file.
  printf '{"fleet_cap": 0, "min_free_memory_mb": 0}\n' >"$conf"
  run "${executor[@]}" && bad=1
  said 'blocked_reason=fleet_cap_exceeded' || bad=1
  # A memory check that crashes is named, and the spawn goes on.
  printf '{"min_free_memory_mb": 0}\n' >"$conf"
  real="$(command -v python3)" && mkdir -p "$stub" || return 1
  printf '#!/bin/sh\ncase "$*" in *fx_engine.fleet.memory*) exit 1 ;; esac\nexec "%s" "$@"\n' "$real" >"$stub/python3"
  chmod +x "$stub/python3"
  run env PATH="$stub:$PATH" "${executor[@]}" || bad=1
  said 'NOTE: the free-memory check failed' || bad=1
  rm -f "$conf"
  [[ ! -e "$conf.walk" ]] || mv "$conf.walk" "$conf"
  if [ "$L" = 2 ]; then
    [ "$(fleet_home "$other")" = "$before" ] || { echo "the home folder's fleet records were touched: $(ls "$other")"; bad=1; }
    rm -rf "$other"
    [ -z "$had_other" ] || mv "$other.walk" "$other"
  fi
  return "$bad"
}

# A builder started without isolation runs pwd in the project's main checkout;
# the folder its prompt tells it to stop in must be that one.
prompt_stops_in_main() {
  local named here
  named="$(sed -n 's/^If that prints \(.*\) (the repo root, not a worktree).*/\1/p' <<<"$OUT" | head -1)"
  here="$(cd "$P" && pwd -P)"
  [ "$named" = "$here" ] && return 0
  echo "a builder in the main checkout $here is not told to stop: the prompt names '$named'"
  return 1
}

# prompt_paths_exist <worktree>: read a prompt on stdin and check, from that
# worktree, each path with a file ending and each "python3 -m" module in it.
prompt_paths_exist() {
  python3 -I - "$1" 3<&0 <<'PY'
import importlib.util, os, re, sys
wt = sys.argv[1]
text = os.fdopen(3).read()
# The list under this heading names commands a builder must not run, so those
# need not exist. Only its bullet lines are left out; the rest is checked.
text = re.sub(r"(?ms)(^## HARD STOP — NO CLAUDE SPAWN$(?:(?!^## ).)*?rule is yours to keep:\n\n)(?:^- [^\n]*\n)+", r"\1", text)
# Not files a fresh worktree has: written while working, or a made-up example.
MADE = {".autonomous-team/pending-prs.json", "path/to/file"}
PATH = r"[\w.$~{}<>*/-]*/[\w.$~{}<>*-]+\.(?:sh|py|md|json|jsonl|yml|yaml|toml|tmpl)(?![\w.])"
bad = []
for ref in sorted(set(re.findall(PATH, text))):
    name = re.sub(r"^\$\{?AGENT_REPO_ROOT\}?/", "", ref)
    # A placeholder, or a file of the user's own account.
    if any(c in name for c in "<>*") or name.startswith(("$HOME", "~", "//")) or name in MADE:
        continue
    if not os.path.isfile(os.path.join(wt, name)):
        bad.append(ref)
os.chdir(wt)
sys.path.insert(0, wt)
for mod in sorted(set(re.findall(r"python3? -m ([A-Za-z_][\w.]*[A-Za-z0-9_])", text))):
    if importlib.util.find_spec(mod.split(".")[0]) is None:
        bad.append("python3 -m " + mod)
for ref in bad:
    print("a builder is told to use a file its worktree does not have: " + ref)
sys.exit(1 if bad else 0)
PY
}

# Files the engine folder holds and what is in them, caches aside: nothing in a
# day may add or change one in layout 2, where that folder is not the project.
engine_files() {
  (cd "$E" && find . \( -name __pycache__ -o -name .venv -o -name .git \) -prune -o -type f -exec sha256sum {} + \
    | awk '{print $2 " " $1}' | LC_ALL=C sort)
}
engine_untouched() { diff <(cat "$WORK/engine.before") <(engine_files); }

coldstart() { COLDSTART_STATE_ROOT="$HOME" bash "$E/scripts/coldstart.sh" --path "$P" --name widget --mode existing; }
coldstart_fresh() {
  rm -f "$HOME/.widget-state/project.json"
  coldstart && test -s "$HOME/.widget-state/project.json"
}
set_owner() {
  python3 - "$P/.autonomous-team/config.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d.update(boss_github_username="example-owner", bot_account="example-bot")
# The project declares its tests; without any, Gate 1 lets nothing merge. This
# one fails for a change that adds the file it looks for.
d["tests"] = {"command": ["sh", "-c", "test ! -e make-tests-fail"]}
json.dump(d, open(sys.argv[1], "w"), indent=2)
PY
}
coldstart_wiring() { set_owner && run coldstart && said 'boss_github_username is configured and valid'; }
# The project's settings must carry the sandbox hook for every tool it guards.
guard_registered() {
  hook_files_exist || return 1
  python3 - "$P/.claude/settings.json" "$L" <<'PY'
import json, sys
# The whole command: a hook that only prints the path guards nothing.
script = "$CLAUDE_PROJECT_DIR/%shooks/sandbox.py" % (".fulcrumaxe/engine/" if sys.argv[2] == "2" else "")
forms = ("python3 " + script, 'python3 "%s"' % script)
have = {e.get("matcher") for e in json.load(open(sys.argv[1]))["hooks"]["PreToolUse"]
        for h in e.get("hooks", []) if h.get("command") in forms}
missing = {"Bash", "Edit", "Write", "NotebookEdit", "Agent", "EnterWorktree"} - have
sys.exit("sandbox hook missing for: " + ", ".join(sorted(missing)) if missing else 0)
PY
}
# hook_says <cwd> <payload fields>: the exit status and words of the guard.
hook_says() {
  local rc=0
  OUT="$(printf '{%s,"cwd":"%s","session_id":"s"}' "$2" "$1" \
    | (cd "$1" && CLAUDE_PROJECT_DIR="$P" python3 "$E/hooks/sandbox.py") 2>&1)" || rc=$?
  printf '%s\n' "$OUT"
  return "$rc"
}
# A sub-agent (its cwd is under .claude/worktrees/) may not spawn or merge; it
# may write in its own worktree, and the main session may spawn.
guard_refuses() {
  local wt="$P/.claude/worktrees/agent-walk" rc payload bad=0
  local spawn='"tool_name":"Agent","tool_input":{"prompt":"x","subagent_type":"executor"}'
  test -f "$E/hooks/sandbox.py" || { echo "no hook file"; return 1; }
  mkdir -p "$wt"
  for payload in "$spawn" '"tool_name":"Bash","tool_input":{"command":"gh pr merge 1 --squash"}'; do
    rc=0; hook_says "$wt" "$payload" || rc=$?
    { [ "$rc" -eq 2 ] && said 'blocked by sandbox'; } || { echo "not refused (exit $rc): $payload"; bad=1; }
  done
  hook_says "$wt" "\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$wt/note.txt\",\"content\":\"x\"}" \
    || { echo "a builder could not write in its own worktree"; bad=1; }
  hook_says "$P" "$spawn" || { echo "the main session could not spawn"; bad=1; }
  rmdir "$wt"
  return "$bad"
}
# Every command registered for a hook, in either settings file, must name files
# that exist: python exits 2 on a missing one, which a hook reads as "block".
hook_files_exist() {
  CLAUDE_PROJECT_DIR="$P" python3 - <<'PY'
import json, os, re, sys
root, missing = os.environ["CLAUDE_PROJECT_DIR"], []
for name in ("settings.json", "settings.local.json"):
    path = os.path.join(root, ".claude", name)
    if not os.path.isfile(path):
        continue
    for event, entries in json.load(open(path)).get("hooks", {}).items():
        for hook in (h for e in entries for h in e.get("hooks", [])):
            command = hook.get("command", "")
            for script in re.findall(r"[^\s\"']+\.(?:py|sh)\b", command):
                if not os.path.isfile(os.path.join(root, script.replace("$CLAUDE_PROJECT_DIR", root))):
                    missing.append(f"{name} {event}: no such file: {command}")
print("\n".join(missing), end="")
sys.exit(1 if missing else 0)
PY
}
# The morning with its sweeps. The stubs above keep them away from this
# machine's processes, services and network. A sweep reports a failure in the
# output and still exits 0, so the output is read.
start_the_day() {
  rm -f "$P"/.autonomous-team/PLAN-*.md
  run bash "$E/scripts/start-the-day.sh" || return 1
  hook_files_exist || return 1
  # "STALENESS: UNREACHABLE" is the advisory that the code plane cannot be asked,
  # which here it cannot: there is no network.
  if grep -v 'STALENESS: UNREACHABLE' <<<"$OUT" \
    | grep -E "FAILED|failed|can't open file|Traceback|No such file or directory|Less than 4 symlinks"; then
    echo "a part of the morning failed"; return 1
  fi
  test -s "$P/.autonomous-team/PLAN-$(date +%F).md" || { echo "no plan for today in the project"; return 1; }
  said 'Ready to drive' || return 1
  ! grep -qE 'setup-state-dir failed|No PLAN-\*\.md file found|duckdb read failed' <<<"$OUT" && { [ "$L" = 1 ] || engine_untouched; }
}
preflight() { run bash "$E/scripts/preflight-full.sh" && said '=== All checks passed ==='; }
# A pull request head: a clone of the project with one change committed.
gate1() {
  local head receipt
  rm -rf "$WORK/head$L"
  git clone -q "$P" "$WORK/head$L" || return 1
  printf 'change\n' >> "$WORK/head$L/README.md"
  git -C "$WORK/head$L" commit -q -am change || return 1
  head="$(git -C "$WORK/head$L" rev-parse HEAD)"
  echo "$head" > "$WORK/sha$L"
  STUB_SHA="$head" bash "$E/scripts/gate1-invoke.sh" --pr 77 --tree "$WORK/head$L" --pr-head-sha "$head" || return 1
  receipt="$(find "$HOME" -path "*/gate1-receipts/acme__widget/77-$head.json")"
  { [ -n "$receipt" ] && grep -qF "\"$head\"" "$receipt"; } || { echo "no receipt naming commit $head"; return 1; }
}
merge() {
  rm -f "$WORK/merged"
  find "$P" -path '*/hook-events/done/*.json' -delete
  STUB_SHA="$(cat "$WORK/sha$L")" AUTONOMOUS_TEAM_LOG_FILE="$WORK/team$L.log" MERGE_AND_HOOK_LOG_DIR="$WORK" \
    MERGE_GATE_TEST_MODE=1 FX_TEST_GH="$WORK/bin/gh" \
    CI_STATUS_TEST_MODE=1 CI_KILL_SWITCH_OVERRIDE=HTTP_404 CI_ENGINE_REPOS_EXTRA="$SLUG" \
    CI_STATUS_TEST_AUDIT_FILE="$WORK/audit$L.jsonl" CI_MERGE_PROBE_ATTEMPTS=1 CI_MERGE_PROBE_INTERVAL=0 CI_MAX_WAIT_SECONDS=15 \
    PR_DEPENDENTS_TEST_MODE=1 PR_DEP_HEADREF_77=add-thing PR_DEP_OPEN_LIST_JSON='[]' \
    PR_PLANE_RESOLVE_OVERRIDE_NAME=discussion PR_PLANE_RESOLVE_OVERRIDE_REPO="$SLUG" \
    bash "$E/scripts/merge-and-hook.sh" --pr 77 || return 1
  grep -qE "^pr merge .* 77 --repo $SLUG" "$WORK/merged" || { echo "the merge was not asked for"; return 1; }
  # The wrapper does not fail when its post-merge hook does nothing; its marker does.
  find "$P" -path '*/hook-events/done/*.json' -exec grep -lE '"pr(_number)?": *"?77\b' {} + 2>/dev/null \
    | grep -q . || { echo "the post-merge hook recorded nothing for pull request 77"; return 1; }
}
# A change that breaks the project's tests: the labels, the markers in the pull
# request body and CI are all green, and the wrapper still has to refuse.
merge_refuses_failed_tests() {
  local head good rc=0
  rm -rf "$WORK/bad$L"
  git clone -q "$P" "$WORK/bad$L" || return 1
  : > "$WORK/bad$L/make-tests-fail"
  git -C "$WORK/bad$L" add make-tests-fail && git -C "$WORK/bad$L" commit -q -m "break the tests" || return 1
  head="$(git -C "$WORK/bad$L" rev-parse HEAD)"
  if STUB_SHA="$head" bash "$E/scripts/gate1-invoke.sh" --pr 77 --tree "$WORK/bad$L" --pr-head-sha "$head"; then
    echo "gate 1 passed a failing test"; return 1
  fi
  good="$(cat "$WORK/sha$L")"
  echo "$head" > "$WORK/sha$L"
  run merge || rc=$?
  echo "$good" > "$WORK/sha$L"
  [ "$rc" -ne 0 ] && [ ! -s "$WORK/merged" ] || { echo "merged although a test failed"; return 1; }
  said 'a test failed: `sh -c test ! -e make-tests-fail` exited 1'
}
update_check() {
  local rc=0
  run bash "$E/scripts/update-check.sh" || rc=$?
  { [ "$rc" -eq 0 ] || [ "$rc" -eq 10 ]; } && said "up to date \(baseline $(git -C "$SRC" rev-parse HEAD)"
}
update_preview() {
  local rc=0
  run bash "$E/scripts/update-apply.sh" --engine-root "$SRC" --dry-run || rc=$?
  { [ "$rc" -eq 0 ] || [ "$rc" -eq 10 ]; } && said 'already up to date' && said 'update-check.sh says: up to date'
}
uninstall_preview() {
  local rc=0
  run bash "$E/scripts/uninstall-engine.sh" --engine-root "$SRC" || rc=$?
  { [ "$rc" -eq 0 ] || [ "$rc" -eq 10 ]; } && said '^would remove [1-9][0-9]* file\(s\)' && said '^preview only'
}
# The real thing, last: no engine file is left, and no hook points at one.
uninstall() {
  run bash "$E/scripts/uninstall-engine.sh" --engine-root "$SRC" --apply || return 1
  said '^removed [1-9][0-9]* file\(s\)' || return 1
  if [ "$L" = 2 ]; then
    # Records written while it ran are not the install's to delete.
    ! find "$P/.fulcrumaxe" -type f ! -path '*/.autonomous-team/*' 2>/dev/null | grep -m5 . || { echo "engine files are left"; return 1; }
  fi
  ! grep -qE 'FULCRUMAXE:BEGIN|LOOP_BOOTSTRAP_TEAM_LEAD' "$P/CLAUDE.md" 2>/dev/null || { echo "CLAUDE.md still has the engine's section"; return 1; }
  hook_files_exist
}

# Layout 2 walks its day next to another project of the same user, with its own
# install and state folder, and next to the home-folder state of a team that
# runs from an engine checkout. The day may write to the walked project and its
# own state folder, nothing else.
neighbour() {
  N="$WORK/neighbour"
  git init -q -b main "$N" && git -C "$N" commit -q --allow-empty -m base || return 1
  bash "$SRC/loop-bootstrap/bootstrap.sh" --repo other/team --layout 2 "$N" >"$WORK/neighbour.log" 2>&1 \
    || { tail -25 "$WORK/neighbour.log"; return 1; }
  local d
  for d in "$HOME/.gadget-state" "$HOME/.autonomous-forever-state"; do
    mkdir -p "$d/blackboard"
    printf '{"repo": "other/team"}\n' > "$d/project.json"
    printf 'records\n' > "$d/audit.jsonl"; printf 'db\n' > "$d/state.db"
  done
  echo "$N" > "$HOME/.gadget-state/owner-project"
  python3 - "$N/.autonomous-team/project.json" "$HOME/.gadget-state" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1])) if os.path.exists(sys.argv[1]) else {}
d.update(repo="other/team", state_dir=sys.argv[2])
json.dump(d, open(sys.argv[1], "w"), indent=2)
PY
}
# Every file, link and folder of the neighbour and of the home folder, the
# walked project's own state folder aside.
beside() {
  (cd "$WORK" && find "neighbour" "home$L" -path "home$L/.widget-state" -prune -o \
    \( -type f -exec sha256sum {} + \) -o \( -type l -printf '%p -> %l\n' \) -o \( -type d -print \) | LC_ALL=C sort)
}
neighbour_untouched() { diff <(cat "$WORK/beside.before") <(beside); }
name_taken() {
  local rc=0 before; before="$(beside)"
  OUT="$(COLDSTART_STATE_ROOT="$HOME" bash "$E/scripts/coldstart.sh" --path "$P" --name gadget --mode existing 2>&1)" || rc=$?
  printf '%s\n' "$OUT"
  [ "$rc" -ne 0 ] && said "belongs to $WORK/neighbour" && said "name 'gadget' is taken" \
    && said 'for example: --name gadget-2' && [ "$before" = "$(beside)" ]
}
# Without a configured state folder the morning stops; the home folder is not a fallback.
no_state_dir() {
  local rc=0 before
  cp "$P/.autonomous-team/project.json" "$WORK/project.json.saved"
  python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); del d["state_dir"]; json.dump(d, open(p,"w"), indent=2)' \
    "$P/.autonomous-team/project.json" || return 1
  before="$(beside)"
  OUT="$(bash "$E/scripts/start-the-day.sh" 2>&1)" || rc=$?
  printf '%s\n' "$OUT"
  cp "$WORK/project.json.saved" "$P/.autonomous-team/project.json"
  [ "$rc" -ne 0 ] && said 'no state folder for this project' && [ "$before" = "$(beside)" ]
}

# A state folder is one project's. Whatever points a project at another's (a
# copy of the project, its settings, a link, the variable, an older folder that
# carries no owner), it stops with a reason and the other folder keeps every byte.
MINE_NAME=.widget-state
contents() { (cd "$1" && find . \( -type f -exec sha256sum {} + \) -o \( -type l -printf '%p -> %l\n' \) -o -print | LC_ALL=C sort); }
point_state_at() {
  python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["state_dir"]=sys.argv[2]; json.dump(d, open(p,"w"), indent=2)' \
    "$P/.autonomous-team/project.json" "$1"
}
spawn_at() { bash "$1/.fulcrumaxe/engine/scripts/spawn-agent.sh" --role executor --discussion 1 --task-prompt "walk task" --isolation worktree; }
# refused <words> <command...>: fails, and says why.
refused() {
  local words="$1"; shift
  if OUT="$("$@" 2>&1)"; then echo "ran, though it must not: $*"; return 1; fi
  said "$words" || { echo "  command: $*"; tail -4 <<<"$OUT"; return 1; }
}
# The guard as Claude Code runs it, on a command it blocks and records.
hook_record() { printf '{"cwd":"%s","tool_name":"Bash","tool_input":{"command":"gh pr merge 1 --squash"}}' "$1/.claude/worktrees/agent-x" | python3 "$1/.fulcrumaxe/engine/hooks/sandbox.py"; }

other_folder_refused() {
  local bad=0 named before; before="$(beside)"
  cp "$P/.autonomous-team/project.json" "$WORK/project.json.saved"
  ln -sfn "$HOME/.gadget-state" "$WORK/alias-state"
  for named in "$HOME/.gadget-state" "$WORK/alias-state"; do
    point_state_at "$named" || bad=1
    refused "belongs to $WORK/neighbour" spawn_at "$P" || bad=1
    hook_record "$P" >/dev/null 2>&1
  done
  cp "$WORK/project.json.saved" "$P/.autonomous-team/project.json"
  # The variable left in a shell by the other project, or naming any other folder:
  # it and the project's settings disagree, and neither is picked silently.
  export AUTONOMOUS_TEAM_STATE_DIR="$HOME/.gadget-state"
  for named in spawn_at start-the-day merge-and-hook post-agent-hook; do
    case "$named" in
      spawn_at) refused "unset the variable" spawn_at "$P" || bad=1 ;;
      merge-and-hook) refused "unset the variable" bash "$E/scripts/merge-and-hook.sh" --pr 1 || bad=1 ;;
      *) refused "unset the variable" bash "$E/scripts/$named.sh" || bad=1 ;;
    esac
    said "$HOME/.gadget-state" && said "$HOME/$MINE_NAME" || bad=1
  done
  refused "unset the variable" python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); from fx_engine import state_paths; state_paths.STATE_DIR' "$E" || bad=1
  hook_record "$P" >/dev/null 2>&1
  export AUTONOMOUS_TEAM_STATE_DIR="$WORK/not-configured"
  refused "unset the variable" spawn_at "$P" || bad=1
  [ ! -e "$WORK/not-configured" ] || { echo "the refused folder was made"; bad=1; }
  unset AUTONOMOUS_TEAM_STATE_DIR
  [ "$before" = "$(beside)" ] || { echo "the other project's folder changed"; bad=1; }
  return "$bad"
}

copied_project_refused() {
  local bad=0 copy="$WORK/copy$L" before; before="$(contents "$HOME/$MINE_NAME")"
  cp -a "$P" "$copy" || return 1
  cd "$copy" || return 1   # someone working in the copy
  refused "belongs to $P," spawn_at "$copy" || bad=1
  refused "belongs to $P," bash "$copy/.fulcrumaxe/engine/scripts/start-the-day.sh" || bad=1
  refused "belongs to $P," python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); from fx_engine import state_paths; state_paths.STATE_DIR' "$copy/.fulcrumaxe/engine" || bad=1
  hook_record "$copy" >/dev/null 2>&1
  [ "$before" = "$(contents "$HOME/$MINE_NAME")" ] || { echo "the copy wrote into the original's folder"; bad=1; }
  cd "$P" && rm -rf "$copy"
  return "$bad"
}

# A second coldstart under another name says why, and leaves no folder behind. A variable
# saying "a test is running" lets no other folder through either.
second_name_refused() {
  local bad=0
  refused "already uses the state folder $HOME/$MINE_NAME" env COLDSTART_STATE_ROOT="$HOME" bash "$E/scripts/coldstart.sh" --path "$P" --name second --mode existing || bad=1
  said "unset the variable|is taken" >/dev/null && { echo "misleading advice: $OUT"; bad=1; }
  [ ! -e "$HOME/.second-state" ] || { echo "a folder was left behind"; bad=1; }
  refused "unset the variable" env PYTEST_CURRENT_TEST=x AUTONOMOUS_TEAM_STATE_DIR="$WORK/empty-named" bash "$E/scripts/start-the-day.sh" || bad=1
  [ ! -e "$WORK/empty-named" ] || { echo "the refused folder was made"; bad=1; }
  return "$bad"
}

# Records of another repository with no owner file, as an older team has them.
unmarked_foreign_refused() {
  local bad=0 before old="$HOME/.autonomous-forever-state"; before="$(beside)"
  cp "$P/.autonomous-team/project.json" "$WORK/project.json.saved"
  point_state_at "$old" || return 1
  refused "holds the records of other/team" spawn_at "$P" || bad=1
  refused "holds the records of other/team" env COLDSTART_STATE_ROOT="$HOME" bash "$E/scripts/coldstart.sh" --path "$P" --name autonomous-forever --mode existing || bad=1
  refused "holds the records of other/team" python3 "$E/fx_engine/state_owner.py" claim "$old" || bad=1
  cp "$WORK/project.json.saved" "$P/.autonomous-team/project.json"
  [ "$before" = "$(beside)" ] || { echo "the unmarked folder changed"; bad=1; }
  return "$bad"
}

# An older install of this project keeps running; a moved one needs one command.
older_and_moved() {
  local bad=0 owner="$HOME/$MINE_NAME/owner-project" here; here="$(cd "$P" && pwd -P)"
  # An older running project has records and no owner. A copy of it has the same
  # repository and project.json: neither starts until one command says which it is.
  local copy="$WORK/copy-older" before
  rm -f "$owner"
  rm -rf "$copy"; cp -a "$P" "$copy"
  before="$(cd "$HOME/$MINE_NAME" && find . -type f -exec sha256sum {} + | LC_ALL=C sort)"
  cd "$copy" || return 1
  refused "A copy of a project needs its own" spawn_at "$copy" || bad=1
  refused "A copy of a project needs its own" bash "$copy/.fulcrumaxe/engine/scripts/start-the-day.sh" || bad=1
  cd "$P" || return 1
  [ "$before" = "$(cd "$HOME/$MINE_NAME" && find . -type f -exec sha256sum {} + | LC_ALL=C sort)" ] || { echo "the copy wrote into the folder"; bad=1; }
  refused "no owner yet" spawn_at "$P" || bad=1
  run python3 "$E/fx_engine/state_owner.py" claim "$HOME/$MINE_NAME" || bad=1
  [ "$(cat "$owner" 2>/dev/null)" = "$here" ] || { echo "the folder was not marked"; bad=1; }
  OUT="$(spawn_at "$P" 2>&1)" || { echo "refused after claim: $OUT"; bad=1; }
  cd "$copy" || return 1
  refused "belongs to $here" spawn_at "$copy" || bad=1
  refused "which exists" python3 "$copy/.fulcrumaxe/engine/fx_engine/state_owner.py" claim "$HOME/$MINE_NAME" || bad=1
  cd "$P" && rm -rf "$copy"
  echo "$WORK/was-here" > "$owner"
  refused "which no longer exists" spawn_at "$P" || bad=1
  said "state_owner.py claim" || bad=1
  run python3 "$E/fx_engine/state_owner.py" claim "$HOME/$MINE_NAME" || bad=1
  OUT="$(spawn_at "$P" 2>&1)" || { echo "refused after claim: $OUT"; bad=1; }
  return "$bad"
}

# A project set up and used for a day with an earlier engine (before a state folder
# had a recorded owner), then updated with this one.
OLD_ENGINE=021ea867a0cfddd20b354b95728c469ff57373dd
# The documented /update, run as commands/update.md says, on an earlier root-layout
# install in a folder with a space in its name. $1 of update_run is the expected exit.
update_run() { local want="$1" rc=0; run bash "$P/scripts/update-apply.sh" --engine-root "$SRC" || rc=$?; [ "$rc" = "$want" ] || { echo "update exited $rc, not $want"; return 1; }; }
# The records folder's names and contents. audit* is left out, unread: it is the
# team's audit log, which tests do not touch.
records_of() { (cd "$1" && find . ! -name 'audit*' | LC_ALL=C sort && find . -type f ! -name 'audit*' -exec cksum {} + | LC_ALL=C sort -k3); }
documented_update_from_earlier() {
  local old="$WORK/old-engine" owner here E P STUB_ORIGIN HOME links_before cmd sums copy="$WORK/d copy"
  local -x STUB_BEHIND=3  # there is something to apply
  rm -rf "$old" "$WORK/d w" "$WORK/homeD" "$WORK/originD.git" "$copy"
  mkdir -p "$old" "$WORK/d w" "$WORK/homeD"
  git -C "$SRC" cat-file -e "$OLD_ENGINE^{commit}" 2>/dev/null \
    || git -C "$SRC" fetch -q --depth 1 origin "$OLD_ENGINE" || { echo "the earlier engine $OLD_ENGINE cannot be fetched"; return 1; }
  git -C "$SRC" archive "$OLD_ENGINE" | tar -x -C "$old" || return 1
  git init -q -b main "$old" && git -C "$old" add -A && git -C "$old" commit -q -m earlier || return 1
  export HOME="$WORK/homeD" STUB_ORIGIN="$WORK/originD.git"
  P="$WORK/d w"; E="$P"  # root layout: coldstart is the project's own
  git init -q -b main "$P" && git -C "$P" commit -q --allow-empty -m base && cd "$P" || return 1
  run bash "$old/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 1 "$P" >"$WORK/old.log" || { tail -20 "$WORK/old.log"; return 1; }
  git init -q --bare "$STUB_ORIGIN"
  git -C "$P" remote add origin "git@github.com:$SLUG.git"
  coldstart >"$WORK/old.log" 2>&1 && set_owner && coldstart >"$WORK/old.log" 2>&1 || { tail -20 "$WORK/old.log"; return 1; }
  owner="$HOME/.widget-state/owner-project"; here="$(cd "$P" && pwd -P)"
  [ ! -e "$owner" ] || { echo "the earlier engine wrote an owner file; this step proves nothing"; return 1; }
  links_before="$(links_of "$P")"
  [ "$(grep -c " $HOME/.widget-state/" <<<"$links_before")" -ge 3 ] || { echo "coldstart made no record links: $links_before"; return 1; }
  # The person has changed an engine script, an agent card and CLAUDE.md, inside the
  # engine's marked section and outside it, and committed.
  [ -f "$P/scripts/preflight-full.sh" ] || { echo "no engine script to change"; return 1; }
  echo '# mine: script' >> "$P/scripts/preflight-full.sh"
  echo 'mine: card' >> "$P/.claude/agents/executor.md"
  # Things of the person's that look like the engine's: they hold the engine's address,
  # or are a hook at a similar path. An update leaves them byte for byte.
  local address='git clone https://github.com/fulcrumaxe/fulcrumaxe tools' own mine
  echo "mine: $address" >> "$P/.claude/agents/executor.md"
  own=(scripts/my-deploy.sh .claude/agents/my-helper.md .claude/commands/my-note.md hooks/my-untracked.sh requirements.txt
    tools/scripts/post-agent-hook.sh)
  mkdir -p "$P/tools/scripts"
  for mine in "${own[@]}"; do echo "# $address" >> "$P/$mine"; done
  python3 - "$P/.claude/settings.json" <<'OWN_HOOK_PY'
import json, sys
doc = json.load(open(sys.argv[1]))
doc["hooks"].setdefault("SubagentStop", []).append(
    {"matcher": "x", "hooks": [{"type": "command", "command": 'bash "$CLAUDE_PROJECT_DIR/tools/scripts/post-agent-hook.sh"'}]})
doc.setdefault("env", {})["MADE_UP_KEY"] = "not-a-real-key"
json.dump(doc, open(sys.argv[1], "w"), indent=2)
OWN_HOOK_PY
  # settings.json can hold keys: its saved copy must stay as private as the original and
  # out of git, also against a .gitignore of the person's that asks for it.
  chmod 600 "$P/.claude/settings.json" || return 1
  printf '!.autonomous-team/adopted-originals/\n!.autonomous-team/adopted-originals/**\n' >> "$P/.gitignore"
  local own_sums; own_sums="$(cd "$P" && cksum "${own[@]}" .claude/agents/executor.md)" || return 1
  sed -i '/LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START/a mine: inside the section' "$P/CLAUDE.md"
  echo 'mine: outside the section' >> "$P/CLAUDE.md"
  grep -qx 'mine: inside the section' "$P/CLAUDE.md" || { echo "CLAUDE.md has no engine section"; return 1; }
  git -C "$P" add -A && git -C "$P" reset -q hooks/my-untracked.sh && git -C "$P" commit -q -m mine && git -C "$P" push -q origin main || return 1
  # The installed update script predates --preview-of: it previews, and the apply refuses.
  # Stopping after the preview leaves the project and the records byte for byte, apart
  # from the note that a preview was shown, and no copy behind.
  local whole
  sums="$(records_of "$HOME/.widget-state")" || return 1
  whole="$(project_of "$P")" || return 1
  rm -rf "$WORK/tmpcheck" && mkdir "$WORK/tmpcheck" || return 1
  TMPDIR="$WORK/tmpcheck" update_run 10 || return 1
  said 'you have changed since' && said '^  scripts/preflight-full.sh' || return 1
  [ "$(records_of "$HOME/.widget-state")" = "$sums" ] || { echo "the old script's preview changed the records"; diff <(printf '%s\n' "$sums") <(records_of "$HOME/.widget-state"); return 1; }
  [ "$(project_of "$P")" = "$whole" ] || { echo "the preview changed the project"; diff <(printf '%s\n' "$whole") <(project_of "$P"); return 1; }
  [ -z "$(ls -A "$WORK/tmpcheck")" ] || { echo "the preview left: $(ls -A "$WORK/tmpcheck")"; return 1; }
  # A real project that lies where a preview copy would, without every mark of one.
  local tmpd="$WORK/d tmp"
  rm -rf "$tmpd" && mkdir -p "$tmpd/gh-config" && cp -a "$P" "$tmpd/mirror" || return 1
  refused "claim --here" env FX_SKIP_MEMORY_SEED=1 GH_CONFIG_DIR="$tmpd/gh-config" bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" "$tmpd/mirror" || return 1
  update_run 20 || return 1
  [ ! -e "$owner" ] || { echo "the update recorded an owner"; return 1; }
  cmd="$(grep -o 'run: cd .*' <<<"$OUT" | head -1)"; cmd="${cmd#run: }"
  [ -n "$cmd" ] && ! grep -q 'mirror' <<<"$cmd" || { echo "no command naming the project: $cmd"; return 1; }
  run bash -c "$cmd" || return 1
  [ "$(cat "$owner")" = "$here" ] || { echo "the command recorded $(cat "$owner")"; return 1; }
  cd "$P" || return 1
  update_run 0 || return 1
  [ "$(links_of "$P")" = "$links_before" ] || { echo "the update changed a link"; return 1; }
  # Neither change is lost: the script's is saved aside and named, the card stays.
  said 'changed-by-you: scripts/preflight-full.sh' && said "CLAUDE.md: the engine's text in it changed" || return 1
  grep -qx '# mine: script' "$P"/.autonomous-team/adopted-originals/*/scripts/preflight-full.sh || { echo "the changed script was not saved"; return 1; }
  grep -qx 'mine: inside the section' "$P"/.autonomous-team/adopted-originals/*/CLAUDE.md || { echo "CLAUDE.md was not saved"; return 1; }
  grep -qx 'mine: outside the section' "$P/CLAUDE.md" || { echo "the person's own CLAUDE.md text is gone"; return 1; }
  grep -qx 'mine: card' "$P/.claude/agents/executor.md" || { echo "the changed card was overwritten"; return 1; }
  [ "$(cd "$P" && cksum "${own[@]}" .claude/agents/executor.md)" = "$own_sums" ] \
    || { echo "the update changed a file of the person's"; diff <(printf '%s\n' "$own_sums") <(cd "$P" && cksum "${own[@]}" .claude/agents/executor.md); return 1; }
  grep -qF 'tools/scripts/post-agent-hook.sh' "$P/.claude/settings.json" || { echo "the person's own hook is gone"; return 1; }
  grep -qF 'tools/scripts/post-agent-hook.sh' "$P"/.autonomous-team/adopted-originals/*/.claude/settings.json \
    || { echo "settings.json was not saved before the change"; return 1; }
  local kept
  for kept in "$P"/.autonomous-team/adopted-originals/*/.claude/settings.json "$P/.claude/settings.json"; do
    [ -n "$(find "$kept" -perm 600)" ] || { echo "$kept is open to more than the original was"; return 1; }
  done
  ! git -C "$P" status --porcelain --untracked-files=all | grep -q adopted-originals \
    || { echo "git sees a saved original"; return 1; }
  git -C "$P" add -A && git -C "$P" reset -q hooks/my-untracked.sh && git -C "$P" commit -q -m update && git -C "$P" push -q origin main || return 1
  [ -z "$(git -C "$P" ls-files .autonomous-team/adopted-originals)" ] || { echo "saved originals were committed"; return 1; }
  L=1 start_the_day || return 1
  # Now the new update script is installed. Its preview judges by the project itself,
  # names it, and writes neither an owner nor the records; a copy is refused.
  cp -a "$P" "$copy" || return 1
  cd "$copy" || return 1
  P="$copy" update_run 20 || return 1
  said "belongs to $here," || return 1
  cd "$here" || return 1
  rm -f "$owner"
  sums="$(records_of "$HOME/.widget-state")" || return 1
  update_run 20 || return 1
  [ ! -e "$owner" ] || { echo "a preview recorded an owner"; return 1; }
  [ "$(records_of "$HOME/.widget-state")" = "$sums" ] || { echo "the preview changed the records"; return 1; }
  cmd="$(grep -o 'run: cd .*' <<<"$OUT" | head -1)"; cmd="${cmd#run: }"
  [ -n "$cmd" ] && ! grep -q 'mirror' <<<"$cmd" || { echo "no command naming the project: $cmd"; return 1; }
  run bash -c "$cmd" || return 1
  cd "$here" || return 1
  # With the owner recorded: the new script's preview names a changed file, stopping
  # there changes nothing, and the apply saves it aside.
  echo '# mine: later' >> "$P/scripts/preflight-full.sh"
  sed -i '/LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START/a mine: later, inside' "$P/CLAUDE.md"
  [ -f "$P/requirements-fulcrumaxe.txt" ] || { echo "no engine dependency list beside the person's"; return 1; }
  echo '# mine: dependency' >> "$P/requirements-fulcrumaxe.txt"
  sums="$(records_of "$HOME/.widget-state")" || return 1
  rm -f "$P/.autonomous-team/update-preview.json"
  whole="$(project_of "$P")" || return 1
  rm -rf "$WORK/tmpcheck" && mkdir "$WORK/tmpcheck" || return 1
  TMPDIR="$WORK/tmpcheck" update_run 10 || return 1
  said 'you have changed since' && said '^  scripts/preflight-full.sh' || return 1
  said 'engine section the apply rewrites' && said '^  CLAUDE.md' || return 1
  [ "$(records_of "$HOME/.widget-state")" = "$sums" ] || { echo "the preview changed the records"; return 1; }
  [ "$(project_of "$P")" = "$whole" ] || { echo "the preview changed the project"; diff <(printf '%s\n' "$whole") <(project_of "$P"); return 1; }
  [ -z "$(ls -A "$WORK/tmpcheck")" ] || { echo "the preview left: $(ls -A "$WORK/tmpcheck")"; return 1; }
  update_run 0 || return 1
  grep -qx '# mine: later' "$P"/.autonomous-team/adopted-originals/*/scripts/preflight-full.sh || { echo "the later change was not saved"; return 1; }
  grep -qx 'mine: later, inside' "$P"/.autonomous-team/adopted-originals/*/CLAUDE.md || { echo "the later CLAUDE.md was not saved"; return 1; }
  said 'changed-by-you: requirements-fulcrumaxe.txt' || return 1
  grep -qx '# mine: dependency' "$P"/.autonomous-team/adopted-originals/*/requirements-fulcrumaxe.txt || { echo "the engine's list, changed, was not saved"; return 1; }
}
# A project's files, folders and links, without the note that a preview was shown.
# The records behind its links are records_of's; audit files are left out unread.
project_of() { (cd "$1" && find . ! -name 'audit*' ! -path ./.autonomous-team/update-preview.json -printf '%y %p %l\n' | LC_ALL=C sort && find . -type f ! -name 'audit*' ! -path ./.autonomous-team/update-preview.json -exec cksum {} + | LC_ALL=C sort -k3); }
links_of() { find "$1" -path "$1/.claude/worktrees" -prune -o -type l -printf '%p %l\n' | LC_ALL=C sort; }
# /update run from a linked worktree. Its .git is a file that leads to the real
# repository: copied into the preview, `git init` and `git config` there would work on
# that repository. The preview and the apply also hand the installer the same FX_*
# variables.
update_from_worktree() {
  local newer="$WORK/newer-wt" main="$WORK/wt-main" wt="$WORK/wt linked" envlog="$WORK/wt-env" P E HOME STUB_ORIGIN config rc=0
  local -x STUB_BEHIND=3
  rm -rf "$newer" "$main" "$wt" "$envlog" "$WORK/homeW"
  mkdir -p "$main" "$WORK/homeW"
  export HOME="$WORK/homeW"
  git init -q -b main "$main" && git -C "$main" config user.email person@example.com \
    && git -C "$main" commit -q --allow-empty -m base || return 1
  run bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 1 "$main" >"$WORK/wt.log" || { tail -20 "$WORK/wt.log"; return 1; }
  git -C "$main" add -A && git -C "$main" commit -q -m install && git -C "$main" worktree add -q -b side "$wt" || return 1
  cp -a "$SRC" "$newer" && echo '# newer' >> "$newer/scripts/start-the-day.sh" \
    && sed -i '1a [ -z "${FX_WALK_ENVLOG:-}" ] || echo "${FX_PROJECT_ROOT-unset} ${FX_LAYOUT-unset} ${FX_ENGINE_DIR-unset}" >> "$FX_WALK_ENVLOG"' "$newer/loop-bootstrap/bootstrap.sh" \
    && git -C "$newer" add -A && git -C "$newer" commit -q -m newer || return 1
  config="$(cat "$main/.git/config")"
  cd "$wt" || return 1
  FX_WALK_ENVLOG="$envlog" run bash "$wt/scripts/update-apply.sh" --engine-root "$newer" || rc=$?
  [ "$(cat "$main/.git/config")" = "$config" ] || { echo "the preview changed the repository's config:"; diff <(printf '%s\n' "$config") "$main/.git/config"; return 1; }
  [ "$rc" = 10 ] || { echo "preview exited $rc"; return 1; }
  [ -z "$(git -C "$main" status --porcelain)" ] || { echo "the preview changed the main checkout"; return 1; }
  FX_WALK_ENVLOG="$envlog" run bash "$wt/scripts/update-apply.sh" --engine-root "$newer" || return 1
  grep -qx '# newer' "$wt/scripts/start-the-day.sh" || { echo "the worktree was not updated"; return 1; }
  [ -z "$(git -C "$main" status --porcelain)" ] && ! grep -qx '# newer' "$main/scripts/start-the-day.sh" || { echo "the main checkout was changed"; return 1; }
  [ "$(cat "$main/.git/config")" = "$config" ] || { echo "the update changed the repository's config"; return 1; }
  [ "$(wc -l < "$envlog")" = 2 ] && [ "$(uniq "$envlog" | wc -l)" = 1 ] || { echo "preview and apply saw different FX_* values:"; cat "$envlog"; return 1; }
}
updated_from_earlier() {
  local old="$WORK/old-engine" owner here E P STUB_ORIGIN HOME
  rm -rf "$old" "$WORK/u" "$WORK/homeU" "$WORK/originU.git"
  mkdir -p "$old" "$WORK/u" "$WORK/homeU"
  git -C "$SRC" cat-file -e "$OLD_ENGINE^{commit}" 2>/dev/null \
    || git -C "$SRC" fetch -q --depth 1 origin "$OLD_ENGINE" || { echo "the earlier engine $OLD_ENGINE cannot be fetched"; return 1; }
  git -C "$SRC" archive "$OLD_ENGINE" | tar -x -C "$old" || return 1
  git init -q -b main "$old" && git -C "$old" add -A && git -C "$old" commit -q -m earlier || return 1
  export HOME="$WORK/homeU" STUB_ORIGIN="$WORK/originU.git"
  P="$WORK/u"; E="$P/.fulcrumaxe/engine"
  git init -q -b main "$P" && git -C "$P" commit -q --allow-empty -m base && cd "$P" || return 1
  run bash "$old/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 2 "$P" >"$WORK/old.log" || { tail -20 "$WORK/old.log"; return 1; }
  python3 -m venv --without-pip --system-site-packages "$E/.venv" || return 1
  [ -L "$E/.venv/bin/python3" ] || { echo "the venv has no interpreter link; this step proves nothing"; return 1; }
  git init -q --bare "$STUB_ORIGIN"
  git -C "$P" remote add origin "git@github.com:$SLUG.git"
  coldstart >"$WORK/old.log" 2>&1 && set_owner && coldstart >"$WORK/old.log" 2>&1 || { tail -20 "$WORK/old.log"; return 1; }
  git -C "$P" add -A && git -C "$P" commit -q -m install && git -C "$P" push -q origin main || return 1
  run bash "$E/scripts/start-the-day.sh" >"$WORK/old.log" || { tail -20 "$WORK/old.log"; return 1; }
  owner="$HOME/.widget-state/owner-project"; here="$(cd "$P" && pwd -P)"
  [ ! -e "$owner" ] || { echo "the earlier engine wrote an owner file; this step proves nothing"; return 1; }
  # The update runs with coldstart's record links and the venv's links where they are.
  # A link that is not one of those still stops it, and is named with its target.
  local links_before link moved="$WORK/u-link"
  links_before="$(links_of "$P")"
  [ "$(grep -c " $HOME/.widget-state/" <<<"$links_before")" -ge 3 ] || { echo "coldstart made no record links: $links_before"; return 1; }
  # With no owner recorded a copy would read the same, so the record links are not
  # kept. This project's engine predates the record: the person writes it.
  refused "owner-project" bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 2 "$P" || return 1
  [ ! -e "$owner" ] || { echo "a refused update recorded an owner"; return 1; }
  # The printed command, run as printed, with the earlier engine still installed.
  local cmd
  cmd="$(grep -o 'run: cd .*' <<<"$OUT" | head -1)"; cmd="${cmd#run: }"
  [ -n "$cmd" ] && [ ! -e "$E/fx_engine/state_owner.py" ] || { echo "no command, or the earlier engine has one: $cmd"; return 1; }
  run bash -c "$cmd" || return 1
  [ "$(cat "$owner")" = "$here" ] || { echo "the command recorded $(cat "$owner")"; return 1; }
  cd "$P" || return 1
  ln -s "$WORK/elsewhere" "$P/.autonomous-team/notes" || return 1
  refused "notes -> $WORK/elsewhere" bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 2 "$P" || return 1
  said "Look at where each one leads" || return 1
  [ "$(grep -c 'a symlink that leaves' <<<"$OUT")" = 1 ] || { echo "one of the engine's own links was refused too: $OUT"; return 1; }
  rm "$P/.autonomous-team/notes"
  # A record link that leads to another folder is not this project's.
  link="$(grep " $HOME/.widget-state/" <<<"$links_before" | head -1)"; link="${link%% *}"
  mv "$link" "$moved" && ln -s "$WORK/elsewhere/${link##*/}" "$link" || return 1
  refused "${link##*/} -> $WORK/elsewhere" bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 2 "$P" || return 1
  mv -f "$moved" "$link" || return 1
  run bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 2 "$P" || return 1
  # Without the links, records with no owner: the update says what the next start stops on.
  mkdir -p "$moved.d" || return 1
  find "$P/.autonomous-team" -maxdepth 1 -type l -exec mv -t "$moved.d" {} + || return 1
  rm -f "$owner"
  run bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 2 "$P" || return 1
  [ ! -e "$owner" ] || { echo "the update recorded an owner: $(cat "$owner")"; return 1; }
  said "BEFORE THE NEXT START: .*state_owner.py claim" || return 1
  mv "$moved.d"/* "$P/.autonomous-team/" || return 1
  # Importing and resolving record nothing.
  refused "no owner yet" python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import fx_engine.server; from fx_engine import state_paths; print(state_paths.STATE_DIR)' "$E" || return 1
  [ ! -e "$owner" ] || { echo "importing the engine recorded an owner"; return 1; }
  # The update's changes are committed, as a person would: start-the-day stops on
  # uncommitted changes to the agent cards.
  git -C "$P" add -A && git -C "$P" commit -q -m update && git -C "$P" push -q origin main || return 1
  # Records and no owner: one command, once. The same repository alone is no proof.
  refused "state_owner.py claim" bash "$E/scripts/start-the-day.sh" || return 1
  said "A copy of a project needs its own" || return 1
  run python3 "$E/fx_engine/state_owner.py" claim "$HOME/.widget-state" || return 1
  run bash "$E/scripts/start-the-day.sh" || return 1
  [ "$(cat "$owner" 2>/dev/null)" = "$here" ] || { echo "the project was not recorded: $(cat "$owner" 2>/dev/null)"; return 1; }
  run spawn_at "$P" || return 1
  [ "$(links_of "$P")" = "$links_before" ] || { echo "the update or the day changed a link"; diff <(printf '%s\n' "$links_before") <(links_of "$P"); return 1; }
  # An update of the now recorded project passes its own import check.
  run bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 2 "$P" || return 1
  [ "$(links_of "$P")" = "$links_before" ] || { echo "the second update changed a link"; return 1; }
  git -C "$P" add -A && { git -C "$P" diff --cached --quiet || git -C "$P" commit -q -m update; } && git -C "$P" push -q origin main || return 1
  # A later engine that installs a file under one of those names is refused, not written
  # over the link or through it.
  local newer="$WORK/newer-engine" records="$HOME/.widget-state/stats.duckdb" sum
  rm -rf "$newer" && cp -a "$SRC" "$newer" || return 1
  sed -i 's|^  fx_commit_stage$|  echo newer > "$TARGET/.autonomous-team/stats.duckdb"\n&|' "$newer/loop-bootstrap/bootstrap.sh"
  grep -q '^  echo newer > ' "$newer/loop-bootstrap/bootstrap.sh" || { echo "the newer engine was not made"; return 1; }
  echo '# only in the newer engine' >> "$newer/scripts/start-the-day.sh"
  sum="$(cksum "$records")" || return 1
  refused "installs a file at .autonomous-team/stats.duckdb" bash "$newer/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 2 "$P" || return 1
  [ "$(links_of "$P")" = "$links_before" ] || { echo "the refused update changed a link"; return 1; }
  [ "$(cksum "$records")" = "$sum" ] || { echo "the refused update wrote through the link"; return 1; }
  ! grep -q 'only in the newer engine' "$E/scripts/start-the-day.sh" || { echo "the refused update installed files"; return 1; }
  run bash "$E/scripts/start-the-day.sh" || return 1
  grep -q '"state_dir": *"'"$HOME"'/.widget-state"' "$P/.autonomous-team/project.json" || { echo "the update changed the state folder setting"; return 1; }
}

# Moving a COPY of a running root-layout project to layout 2 (to try it out) leaves
# the running project's records alone.
migrated_copy() {
  local P E HOME STUB_ORIGIN copy="$WORK/m-copy" before after
  rm -rf "$WORK/m" "$copy" "$WORK/homeM" "$WORK/originM.git"; mkdir -p "$WORK/m" "$WORK/homeM"
  export HOME="$WORK/homeM" STUB_ORIGIN="$WORK/originM.git"
  P="$WORK/m"; E="$P"
  # No background tidying: the project is copied below while nothing may change under it.
  git init -q -b main "$P" && git -C "$P" config gc.auto 0 && git -C "$P" config maintenance.auto false \
    && git -C "$P" commit -q --allow-empty -m base && cd "$P" || return 1
  run bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 1 "$P" >"$WORK/m.log" || { tail -20 "$WORK/m.log"; return 1; }
  mkdir -p "$E/.venv/bin" && ln -s "$(command -v python3)" "$E/.venv/bin/python3"
  git init -q --bare "$STUB_ORIGIN"
  git -C "$P" remote add origin "git@github.com:$SLUG.git"
  coldstart >"$WORK/m.log" 2>&1 && set_owner && coldstart >"$WORK/m.log" 2>&1 || { tail -20 "$WORK/m.log"; return 1; }
  git -C "$P" add -A && git -C "$P" commit -q -m install && git -C "$P" push -q origin main || return 1
  rm -f "$HOME/.widget-state/owner-project"   # a root-layout install of today writes none
  cp -a "$P" "$copy" && cd "$copy" || return 1
  # The record links in a copy still lead to the running project; the installer refuses them.
  rm -rf "$copy/.venv"
  before="$(cd "$HOME/.widget-state" && find . -type f -exec sha256sum {} + | LC_ALL=C sort)"
  refused "owner-project" bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --migrate-layout "$copy" || return 1
  find "$copy" -type l -delete
  git -C "$copy" add -A; git -C "$copy" diff --cached --quiet || git -C "$copy" commit -q -m copy
  run bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --migrate-layout "$copy" >"$WORK/m.log" || { tail -30 "$WORK/m.log"; return 1; }
  test -f "$copy/.fulcrumaxe/engine/scripts/start-the-day.sh" || { echo "the copy was not migrated"; return 1; }
  refused "A copy of a project needs its own" bash "$copy/.fulcrumaxe/engine/scripts/start-the-day.sh" || return 1
  refused "A copy of a project needs its own" spawn_at "$copy" || return 1
  after="$(cd "$HOME/.widget-state" && find . -type f -exec sha256sum {} + | LC_ALL=C sort)"
  [ "$before" = "$after" ] || { echo "the running project's records changed:"; diff <(echo "$before") <(echo "$after"); return 1; }
  # Root layout, no owner: whoever starts first, a copy with links, one without, or the
  # running project, nothing is recorded and each is told what a person does.
  local links_before linked="$WORK/m-linked" bare="$WORK/m-bare" c cmd owner="$HOME/.widget-state/owner-project"
  links_before="$(links_of "$P")"
  [ "$(grep -c " $HOME/.widget-state/" <<<"$links_before")" -ge 3 ] || { echo "no record links: $links_before"; return 1; }
  rm -rf "$linked" "$bare" && cp -a "$P" "$linked" && cp -a "$P" "$bare" || return 1
  find "$bare/.autonomous-team" -maxdepth 1 -type l -delete
  for c in "$linked" "$bare" "$P"; do
    cd "$c" || return 1
    run bash "$c/scripts/start-the-day.sh" || return 1
    said "NOTE: .*has no recorded owner.*A person decides.*claim --here" || return 1
    [ ! -e "$owner" ] || { echo "a start recorded $(cat "$owner")"; return 1; }
  done
  refused "claim --here" bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 1 "$P" || return 1
  cmd="$(grep -o 'run: cd .*' <<<"$OUT" | head -1)"; cmd="${cmd#run: }"
  run bash -c "$cmd" || return 1
  cd "$P" || return 1
  run bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 1 "$P" || return 1
  [ "$(links_of "$P")" = "$links_before" ] || { echo "the update changed a link"; return 1; }
  refused "belongs to $P," bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout 1 "$linked" || return 1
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
  if [ "$L" = 2 ]; then
    neighbour || { FAIL=$((FAIL + 1)); echo "  FAIL: the neighbour project could not be set up"; continue; }
    beside > "$WORK/beside.before"
    step name-taken-refused scripts/coldstart.sh name_taken
  fi

  step coldstart-fresh scripts/coldstart.sh coldstart_fresh
  step coldstart-wiring scripts/coldstart.sh coldstart_wiring
  step guard-registered - guard_registered
  step guard-refuses hooks/sandbox.py guard_refuses
  [ "$L" = 2 ] && step coldstart-engine-untouched - engine_untouched
  git -C "$P" add -A && git -C "$P" commit -q -m coldstart && git -C "$P" push -q origin main
  engine_files > "$WORK/engine.before"   # later steps report their own writes only
  step start-the-day scripts/start-the-day.sh start_the_day
  step spawn-builder scripts/spawn-agent.sh spawn_builder
  step spawn-short-of-memory scripts/spawn-agent.sh spawn_short_of_memory
  if [ "$L" = 2 ]; then
    # No empty-the-script control run for these: without the check they write into
    # the very folders they protect, and the walk would go on from that damage.
    step other-folder-refused - other_folder_refused
    step copied-project-refused - copied_project_refused
    step unmarked-foreign-refused - unmarked_foreign_refused
    step older-and-moved - older_and_moved
    step second-name-refused - second_name_refused
  fi
  step preflight scripts/preflight-full.sh preflight
  step gate1 scripts/gate1-invoke.sh gate1
  engine_files > "$WORK/engine.before"
  step merge scripts/merge-and-hook.sh merge
  # Only layout 2 has an engine folder that must stay as installed.
  [ "$L" = 2 ] && step merge-engine-untouched - engine_untouched
  step merge-refuses-failed-tests scripts/merge-and-hook.sh merge_refuses_failed_tests
  step update-check scripts/update-check.sh update_check
  step update-preview scripts/update-apply.sh update_preview
  step uninstall-preview scripts/uninstall-engine.sh uninstall_preview
  if [ "$L" = 2 ]; then
    step neighbour-untouched - neighbour_untouched
    step update-from-earlier-engine - updated_from_earlier
    step documented-update-from-earlier-engine - documented_update_from_earlier
    step update-from-worktree - update_from_worktree
    step migrated-copy-leaves-the-original - migrated_copy
    step no-state-folder-stops scripts/start-the-day.sh no_state_dir
  fi
  step uninstall scripts/uninstall-engine.sh uninstall
done

# An entry nobody reads would hide nothing and never come off.
while read -r layout name _; do
  case "$layout" in
    ''|'#'*) continue ;;
    1|2) ;;
    *) FAIL=$((FAIL + 1)); echo "  FAIL: tests/day_walk.known: no layout '$layout'"; continue ;;
  esac
  [[ " ${LAYOUTS[*]} " != *" $layout "* ]] || [[ "$RAN" == *"|$layout $name|"* ]] \
    || { FAIL=$((FAIL + 1)); echo "  FAIL: tests/day_walk.known: no step '$layout $name'"; }
done < "$KNOWN"

if [ -s "$WORK/claude-calls" ]; then
  FAIL=$((FAIL + 1)); echo "  FAIL: something started claude:"; head -5 "$WORK/claude-calls"
fi
echo ""
echo "day walk: $PASS as expected, $FAIL not"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]
