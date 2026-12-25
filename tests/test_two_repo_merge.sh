#!/usr/bin/env bash
# tests/test_two_repo_merge.sh: a fresh two-repository install, up to the merge
# of a pull request in the code repository, with no gate bypassed. The code
# repository has no engine files; the test command comes from the plans
# repository as pushed. Local bare repositories behind an ssh stand-in, a gh
# stand-in, no network.
set -uo pipefail

ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); printf '%s\n' "$OUT" | tail -n 30; }
OUT=""

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/root" "$T/bin" "$T/repo" "$T/tmp"
cp "$ENGINE/tests/fixtures/gh_two_repo.py" "$T/bin/gh"
cat >"$T/bin/ssh-stub" <<'STUB'
#!/usr/bin/env bash
cmd="${!#}"
path="${cmd#* }"
path="${path//\'/}"
exec "${cmd%% *}" "$SSH_REPOS/${path##*/}"
STUB
for n in claude tmux systemctl crontab bun; do printf '#!/bin/sh\nexit 1\n' >"$T/bin/$n"; done
# npm: `npm test` runs the package's test script, nothing else.
cat >"$T/bin/npm" <<'STUB'
#!/bin/sh
[ "$1" = test ] || exit 1
exec sh -c "$(python3 -I -c 'import json; print(json.load(open("package.json"))["scripts"]["test"])')"
STUB
for n in ps ss; do printf '#!/bin/sh\nexit 0\n' >"$T/bin/$n"; done
printf '#!/bin/sh\nexit 7\n' >"$T/bin/curl"
for n in pkill pgrep; do printf '#!/bin/sh\nexit 1\n' >"$T/bin/$n"; done
chmod +x "$T/bin/"*
export HOME="$T/home" TMPDIR="$T/tmp" PATH="$T/bin:$PATH" CLAUDE_BIN=/bin/false
export COLDSTART_STATE_ROOT="$T/root" SSH_REPOS="$T" GH_STATE="$T/gh.json" GH_CONFIG_DIR="$T/ghcfg"
export GIT_ALLOW_PROTOCOL=ssh:file GIT_CONFIG_NOSYSTEM=1 GIT_SSH_COMMAND="$T/bin/ssh-stub" GIT_SSH_VARIANT=simple
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export FX_SKIP_MEMORY_SEED=1 BOOTSTRAP_SKIP_TEAMLOG=1 PYTHONDONTWRITEBYTECODE=1 CI_MAX_WAIT_SECONDS=60
unset AUTONOMOUS_TEAM_STATE_DIR AUTONOMOUS_TEAM_REPO AUTONOMOUS_TEAM_REPO_ROOT FX_PROJECT_ROOT FX_LAYOUT FX_ENGINE_DIR

P="$T/repo"
git -C "$T" init -q --bare code.git
git -C "$T" init -q --bare plans.git
git -C "$T/code.git" symbolic-ref HEAD refs/heads/main
git -C "$T/plans.git" symbolic-ref HEAD refs/heads/main
git -C "$P" init -q -b main
echo app >"$P/app.txt"
# The project's own starting code: a test script and a CI workflow.
printf '{"name":"app","scripts":{"test":"test ! -e broken.txt"}}\n' >"$P/package.json"
mkdir -p "$P/.github/workflows"
printf 'name: ci\non: pull_request\njobs:\n  ci:\n    runs-on: ubuntu-latest\n    steps:\n      - run: "true"\n' \
  >"$P/.github/workflows/ci.yml"
# Rules that would hide parts of the engine, and a file of the person's own that
# has to stay out.
printf 'lib/\n.claude/*\n.mcp.json\n' >"$P/.gitignore"
printf '{"mcpServers":{}}\n' >"$P/.mcp.json"
git -C "$P" add -A
git -C "$P" commit -qm base
git -C "$P" remote add origin git@github.com:acme/plans.git
# The plans repository stays truly empty: no README, no main yet.
git -C "$P" push -q "$T/code.git" HEAD:refs/heads/main

run() { OUT="$(cd "$P" && timeout 300 "$@" 2>&1 </dev/null)"; RC=$?; }

# The engine as a checkout someone installs from, without the web front ends
# (so no packages are fetched).
mkdir -p "$T/eng/.venv/bin" && ln -s "$(command -v python3)" "$T/eng/.venv/bin/python3"
for d in .claude scripts loop-bootstrap fx_engine hooks agents commands open-source engine schemas templates; do
  [[ -e "$ENGINE/$d" ]] && cp -r "$ENGINE/$d" "$T/eng/$d"
done
cp "$ENGINE/requirements.txt" "$T/eng/" 2>/dev/null || true

run env COLDSTART_STATE_ROOT="$T/root" bash "$T/eng/scripts/coldstart-unified.sh" --repo acme/plans --path "$P" \
  --name proj --mode existing --code-repo acme/code --code-default-branch main
E="$P/.fulcrumaxe/engine"
if [[ $RC -ne 0 || ! -f "$E/scripts/gate1-invoke.sh" ]]; then
  no "the documented two-repository install finishes"
  echo "Results: $PASS passed, $FAIL failed"
  exit 1
fi
ok "the documented two-repository install finishes"
mkdir -p "$E/.venv/bin" && ln -sfn "$(command -v python3)" "$E/.venv/bin/python3"
if grep -q "nothing from this folder is on the plans repository yet" <<<"$OUT" &&
  grep -q "two_repo_gate.py push" <<<"$OUT"; then
  ok "with an empty plans repository the installer ends with the one command to run"
else
  no "with an empty plans repository the installer ends with the one command to run"
fi

set_tests() { # <JSON argv>: `tests.command` in the project folder's config
  python3 - "$P/.autonomous-team/config.json" "$1" <<'PY'
import json, sys
config = json.load(open(sys.argv[1]))
if sys.argv[2] == "null":
    config.pop("tests", None)
else:
    config["tests"] = {"command": json.loads(sys.argv[2])}
json.dump(config, open(sys.argv[1], "w"), indent=2)
PY
}
missing() { python3 -I "$E/scripts/lib/two_repo_gate.py" missing "$P"; }

# Without any recognisable test command the setting and the push are both named.
mv "$P/package.json" "$T/package.json"
echo true >"$P/run-tests.sh"
run python3 -I "$E/scripts/lib/project_test_command.py" "$P" check
if grep -qF '"tests": {"command": ["bash", "run-tests.sh"]}' <<<"$OUT" &&
  grep -q "two_repo_gate.py push" <<<"$OUT"; then
  ok "a project with no tests is told the setting, its own script and the push command"
else
  no "a project with no tests is told the setting, its own script and the push command"
fi
rm "$P/run-tests.sh"
mv "$T/package.json" "$P/package.json"

git clone -q "$T/code.git" "$T/dev"
pr() { # <number> <file> <content>: a pull request on the code repository
  git -C "$T/dev" fetch -q origin
  git -C "$T/dev" checkout -q -B "fx/pr$1" origin/main
  mkdir -p "$(dirname "$T/dev/$2")"
  printf '%s\n' "$3" >"$T/dev/$2"
  git -C "$T/dev" add -A
  git -C "$T/dev" commit -qm "Add $2"
  git -C "$T/dev" push -q origin "HEAD:refs/heads/fx/pr$1" "HEAD:refs/pull/$1/head"
  python3 - "$GH_STATE" "$1" "$(git -C "$T/code.git" rev-parse main)" <<'PY'
import json, os, sys
path, number, base = sys.argv[1:]
state = json.load(open(path)) if os.path.exists(path) else {}
state.setdefault("prs", {})[number] = {
    "title": "Change " + number, "head": "fx/pr" + number, "baseoid": base, "state": "OPEN",
    "labels": ["code-review-passed"], "body": "Gate 1: PASS\nGate 2: N/A — test\n\nCloses D#1\n"}
json.dump(state, open(path, "w"))
PY
}
# A reviewer's worktree: plans history, so it does not hold the code commit.
git -C "$P" worktree add -q --detach "$P/.claude/worktrees/agent-reviewer" HEAD
gate() { run bash "$E/scripts/gate1-invoke.sh" --pr "$1" --tree "$P/.claude/worktrees/agent-reviewer"; }
merge() { run bash "$E/scripts/merge-and-hook.sh" --pr "$1"; }
merged() { git -C "$T/code.git" cat-file -e "main:$1" 2>/dev/null; }
trees() { git -C "$P" worktree list | wc -l; }

pr 1 two.txt two
gate 1
if [[ $RC -ne 0 ]] && grep -q "two_repo_gate.py push" <<<"$OUT"; then
  ok "before the push the gate says what to commit"
else
  no "before the push the gate says what to commit (rc=$RC)"
fi

FX_START_DAY_FULL=1 run bash "$E/scripts/start-the-day.sh"
if grep -q "Not pulled: Two repositories: nothing from this folder" <<<"$OUT" &&
  ! grep -q "Could not fast-forward" <<<"$OUT" && grep -q "two_repo_gate.py push" <<<"$OUT"; then
  ok "start of day on the empty plans repository names the push instead of failing to pull"
else
  no "start of day on the empty plans repository names the push instead of failing to pull (rc=$RC)"
fi
run bash "$E/scripts/start-the-day.sh"
if grep -q "^Next: put the engine's files on the plans repository\. Run: .*two_repo_gate\.py push" <<<"$OUT"; then
  ok "and the short morning report says to run that command first, whole"
else
  no "and the short morning report says to run that command first, whole (rc=$RC)"
fi
merge 1
if [[ $RC -ne 0 ]] && grep -q "nothing from this folder is on the plans repository" <<<"$OUT"; then
  ok "and the merge refusal names the same cause"
else
  no "and the merge refusal names the same cause (rc=$RC)"
fi
fix="$(missing | sed -n 's/^.* Run: //p')"
git -C "$P" checkout -q -b side
run bash -c "$fix"
if [[ $RC -ne 0 ]] && grep -q "only main is pushed" <<<"$OUT"; then
  ok "the printed command stops off the default branch"
else
  no "the printed command stops off the default branch (rc=$RC)"
fi
git -C "$P" checkout -q main
echo mine >"$P/notes.txt"
git -C "$P" add notes.txt
run bash -c "$fix"
if [[ $RC -ne 0 ]] && grep -qE '^  [0-9a-f]+ base$' <<<"$OUT" && grep -q -- "--with-my-commits" <<<"$OUT" &&
  [[ -z "$(git -C "$T/plans.git" for-each-ref)" ]]; then
  ok "commits of the person's own are listed and not pushed unasked"
else
  no "commits of the person's own are listed and not pushed unasked (rc=$RC)"
fi
run bash -c "$fix --with-my-commits"
if grep -q "go in whole" <<<"$OUT" && grep -qx "  CLAUDE.md" <<<"$OUT"; then
  ok "the files are listed before they are committed"
else
  no "the files are listed before they are committed"
fi
if [[ $RC -eq 0 && -z "$(missing)" ]]; then
  ok "the printed command works on the empty plans repository"
  if grep -qE 'Pushing [0-9]+ engine files and the settings to branch main of acme/plans' <<<"$OUT"; then
    ok "and says first what it pushes where"
  else
    no "and says first what it pushes where"
  fi
else
  no "the printed command works on the empty plans repository (rc=$RC)"
fi
git clone -q "$T/plans.git" "$T/fresh"
if [[ -f "$T/fresh/.fulcrumaxe/engine/scripts/lib/two_repo_gate.py" && -f "$T/fresh/CLAUDE.md" &&
  -f "$T/fresh/.claude/settings.json" && -n "$(find "$T/fresh/.claude/agents" -name '*executor*' 2>/dev/null)" ]]; then
  ok "a fresh clone has the whole engine, whatever the ignore rules say"
else
  OUT="$(ls -a "$T/fresh" "$T/fresh/.claude" 2>&1)"
  no "a fresh clone has the whole engine, whatever the ignore rules say"
fi
if [[ ! -e "$T/fresh/.mcp.json" ]]; then
  ok "an ignored file that was there before stays out"
else
  no "an ignored file that was there before stays out"
fi
if ! git -C "$T/plans.git" cat-file -e main:notes.txt 2>/dev/null &&
  git -C "$P" diff --cached --name-only | grep -qx notes.txt; then
  ok "and leaves what else was staged staged, not committed"
else
  OUT="$(git -C "$P" status --short)"
  no "and leaves what else was staged staged, not committed"
fi

# Both sides changed CLAUDE.md: the failed pull is undone, not left half done.
git clone -q "$T/plans.git" "$T/other"
echo theirs >>"$T/other/CLAUDE.md"
git -C "$T/other" commit -qam "Theirs"
git -C "$T/other" push -q origin HEAD:refs/heads/main
echo mine >>"$P/CLAUDE.md"
push="python3 -I '$E/scripts/lib/two_repo_gate.py' push '$P'"
run bash -c "$push"
if [[ $RC -ne 0 ]] && grep -q "rebase was aborted" <<<"$OUT" && [[ ! -d "$P/.git/rebase-merge" ]] &&
  [[ "$(git -C "$P" branch --show-current)" == main ]] && tail -n 1 "$P/CLAUDE.md" | grep -qx mine; then
  ok "a conflicting pull is aborted and the folder is as before"
else
  no "a conflicting pull is aborted and the folder is as before (rc=$RC)"
fi
git -C "$T/other" revert --no-edit HEAD >/dev/null
git -C "$T/other" push -q origin HEAD:refs/heads/main
run bash -c "$push"
[[ $RC -eq 0 ]] || no "the command succeeds once the conflict is gone (rc=$RC)"

# A code_repo without code_copy (set up by hand) stays on the path it had.
cp "$P/.autonomous-team/config.json" "$T/config.saved"
python3 - "$P/.autonomous-team/config.json" <<'PY'
import json, sys
config = json.load(open(sys.argv[1]))
config.pop("code_copy")
json.dump(config, open(sys.argv[1], "w"), indent=2)
PY
if [[ -z "$(python3 -I "$E/scripts/lib/two_repo_gate.py" is)$(python3 -I "$E/scripts/lib/two_repo_gate.py" plans)$(missing)" ]]; then
  ok "code_repo without code_copy is not treated as two repositories"
else
  no "code_repo without code_copy is not treated as two repositories"
fi
cp "$T/config.saved" "$P/.autonomous-team/config.json"

# A local edit after the push must not count: only what is pushed does.
set_tests '["false"]'
if grep -q "uses the pushed one" <<<"$(missing)"; then
  ok "an unpushed test command is pointed out"
else
  no "an unpushed test command is pointed out"
fi

before="$(trees)"
gate 1
if [[ $RC -eq 0 && "$(trees)" == "$before" ]] && grep -q "via node (npm test)" <<<"$OUT"; then
  ok "gate 1 runs the code repository's test script at the pull request's head and removes its tree"
else
  no "gate 1 runs the code repository's test script at the pull request's head and removes its tree (rc=$RC)"
fi
merge 1
if [[ $RC -eq 0 ]] && merged two.txt; then
  ok "the pull request merges with no gate bypassed"
else
  no "the pull request merges with no gate bypassed (rc=$RC)"
fi

# A command that is committed here but not pushed: the refusal shows the push.
# (After the first merge: a moved base leaves an older pull request untested.)
git -C "$T/dev" fetch -q origin
git -C "$T/dev" checkout -q -B main origin/main
git -C "$T/dev" rm -q package.json
git -C "$T/dev" commit -qm "No test script"
git -C "$T/dev" push -q origin HEAD:refs/heads/main
pr 6 tests/six.sh "true" # an engine folder name with a passing script of its own
set_tests '["true"]'
git -C "$P" commit -qm "Test command" -- .autonomous-team/config.json
gate 6
merge 6
if [[ $RC -ne 0 ]] && grep -q "two_repo_gate.py push" <<<"$OUT" && ! merged tests/six.sh; then
  ok "a committed, unpushed test command: the refusal shows the push command"
else
  no "a committed, unpushed test command: the refusal shows the push command (rc=$RC)"
fi
if grep -q "without a test command" <<<"$OUT"; then
  ok "and without a test command nothing merges, whatever folder the file is in"
else
  no "and without a test command nothing merges, whatever folder the file is in"
fi
set_tests null
git -C "$P" commit -qm "Undo" -- .autonomous-team/config.json
git -C "$T/dev" checkout -q -B main origin/main
git -C "$T/dev" revert --no-edit HEAD >/dev/null
git -C "$T/dev" push -q origin HEAD:refs/heads/main

pr 2 broken.txt x
gate 2
merge 2
if [[ $RC -ne 0 ]] && ! merged broken.txt && ! grep -q "force-no-two-gate" <<<"$OUT"; then
  ok "a failing test keeps the pull request out"
else
  no "a failing test keeps the pull request out (rc=$RC)"
fi

pr 3 .autonomous-team/config.json '{"tests":{"command":["true"]}}'
gate 3
said="$OUT"
merge 3
if [[ $RC -ne 0 ]] && grep -q "changes its own test command" <<<"$said" && ! merged .autonomous-team/config.json; then
  ok "a pull request that brings its own test command is left to a person"
else
  OUT="$said$OUT"
  no "a pull request that brings its own test command is left to a person (rc=$RC)"
fi

# The plans repository names a command; the code repository's main then gets a
# different one: refused, not guessed.
set_tests '["npm","test"]'
run bash -c "$(missing | sed -n 's/^.* Run: //p')"
git -C "$T/dev" fetch -q origin
git -C "$T/dev" checkout -q -B main origin/main
mkdir -p "$T/dev/.autonomous-team"
printf '{"tests":{"command":["true"]}}\n' >"$T/dev/.autonomous-team/config.json"
git -C "$T/dev" add -A
git -C "$T/dev" commit -qm "Another test command"
git -C "$T/dev" push -q origin HEAD:refs/heads/main
pr 4 four.txt four
gate 4
said="$OUT"
merge 4
if [[ $RC -ne 0 ]] && grep -q "give different" <<<"$said" && ! merged four.txt; then
  ok "two different test commands are refused"
else
  OUT="$said$OUT"
  no "two different test commands are refused (rc=$RC)"
fi

pr 5 five.txt five
merge 5
if [[ $RC -ne 0 ]] && ! merged five.txt; then
  ok "a pull request whose tests were never run does not merge"
else
  no "a pull request whose tests were never run does not merge (rc=$RC)"
fi

# A day on which nobody knows about the gate: the merge step alone leads there.
git -C "$T/dev" fetch -q origin # the two commands agree again first
git -C "$T/dev" checkout -q -B main origin/main
git -C "$T/dev" revert --no-edit HEAD >/dev/null
git -C "$T/dev" push -q origin HEAD:refs/heads/main
pr 7 seven.txt seven
merge 7
record="$(sed -n 's/^.* Run: //p' <<<"$OUT" | grep gate1-invoke)"
if [[ $RC -ne 0 && -n "$record" ]] && grep -q "runs this pull request's code on your computer" <<<"$OUT" &&
  ! grep -q "force-no-two-gate" <<<"$OUT"; then
  ok "a merge without a test record prints the command that makes one"
else
  no "a merge without a test record prints the command that makes one (rc=$RC)"
fi
run bash -c "$record"
merge 7
if [[ $RC -eq 0 ]] && merged seven.txt; then
  ok "running exactly that line, the merge step goes through"
else
  no "running exactly that line, the merge step goes through (rc=$RC)"
fi

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
