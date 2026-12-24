#!/usr/bin/env bash
# tests/test_layout2_guards.sh -- do the two layout 2 guards still refuse what
# they are for? Runs scripts/ci/project-root-guard.py in a throwaway repo and
# tests/installed_text_paths.py on a made-up installed project.
#
# Run: bash tests/test_layout2_guards.sh
set -uo pipefail
unset GITHUB_BASE_REF
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
export GIT_AUTHOR_NAME=ci GIT_AUTHOR_EMAIL=ci@example.invalid GIT_COMMITTER_NAME=ci GIT_COMMITTER_EMAIL=ci@example.invalid
PASS=0; FAIL=0
# expect <name> <exit status> <text in the output> <command...>
expect() {
  local name="$1" want="$2" text="$3" rc=0 out; shift 3
  out="$("$@" 2>&1)" || rc=$?
  if [ "$rc" -eq "$want" ] && grep -qF -- "$text" <<<"$out"; then PASS=$((PASS + 1)); echo "  PASS: $name"
  else FAIL=$((FAIL + 1)); echo "  FAIL: $name (exit $rc)"; printf '%s\n' "$out" | head -8 | sed 's/^/        /'; fi
}

echo "=== project-root-guard ==="
R="$WORK/repo"; L="$R/scripts/fixtures/project_root_offenders.txt"
mkdir -p "$R/scripts/ci" "$R/scripts/fixtures" "$R/fx_engine"
cp "$SRC/scripts/ci/project-root-guard.py" "$R/scripts/ci/"
git init -q "$R"
guard() { python3 "$R/scripts/ci/project-root-guard.py" "$@"; }
track() { git -C "$R" add -A; }
printf 'echo ok\n' > "$R/scripts/clean.sh"; : > "$L"; track
git -C "$R" commit -q -m base
expect "a clean tree passes" 0 "OK (0 known" guard

printf 'R="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"\ncd "$R"\n' > "$R/scripts/cds.sh"; track
expect "cd into a self-derived root fails" 1 "scripts/cds.sh" guard
printf 'p="$(fx_project_root)"\n' >> "$R/scripts/cds.sh"
expect "calling the resolver too does not excuse the cd" 1 "scripts/cds.sh" guard
rm "$R/scripts/cds.sh"; track

mkdir -p "$R/scripts/lib"
printf 'cd "$OWN_ROOT"\nsource "$X/lib/sweep.sh"\n' > "$R/scripts/morning.sh"
printf 'run() { local c="${C:-python3 fx_engine/a.py}"; eval "$c"; }\n' > "$R/scripts/lib/sweep.sh"; track
expect "a relative engine call in a library sourced after a cd into the project fails" 1 "scripts/lib/sweep.sh" guard
printf 'echo "run: bash scripts/x.sh"\ncat <<EOF\n  bash scripts/x.sh\nEOF\n' > "$R/scripts/lib/sweep.sh"
expect "the same words as text for a person pass" 0 "OK (0 known" guard
printf 'cd "$OWN_ROOT"\nbash "$REPO_ROOT/scripts/child.sh"\n' > "$R/scripts/morning.sh"
printf 'python3 fx_engine/a.py\n' > "$R/scripts/child.sh"; track
expect "a relative engine call in a script started after a cd into the project fails" 1 "scripts/child.sh" guard
rm "$R/scripts/child.sh"
rm "$R/scripts/morning.sh" "$R/scripts/lib/sweep.sh"; track

printf 'from pathlib import Path\nX = Path(__file__).resolve().parent.parent / ".autonomous-team"\n' > "$R/fx_engine/inline.py"; track
expect "a project path joined onto __file__ fails" 1 "fx_engine/inline.py" guard
printf 'open(".claude/settings.json")\n' > "$R/fx_engine/inline.py"
expect "naming project data without the resolver fails" 1 "never calls the resolver" guard
printf 'from fx_engine import project_paths\nopen(project_paths.root() + "/.claude/settings.json")\n' > "$R/fx_engine/inline.py"
expect "naming project data with the resolver passes" 0 "OK (0 known" guard
printf '"""Writes .autonomous-team/x."""\n# reads CLAUDE.md\n' > "$R/fx_engine/inline.py"
expect "comments and docstrings do not count" 0 "OK (0 known" guard
printf 'open(".claude/x")  # fx-engine-owned: ships with the engine\n' > "$R/fx_engine/inline.py"
expect "a marked line passes and is counted" 0 "1 marker(s)" guard
printf 'open(".claude/x")  # fx-engine-owned\n' > "$R/fx_engine/inline.py"
expect "a marker without a reason fails" 1 "needs a reason" guard
rm "$R/fx_engine/inline.py"; track

printf 'from pathlib import Path\nimport os\nX = os.path.join(os.path.dirname(__file__), ".autonomous-team")\n' > "$R/fx_engine/join.py"; track
expect "os.path.join onto __file__ fails" 1 "fx_engine/join.py" guard
printf 'import os\nfrom fx_engine import project_paths\nHERE = os.path.dirname(os.path.abspath(__file__))\nUP = os.path.dirname(HERE)\nopen(os.path.join(UP, ".claude"))\n' > "$R/fx_engine/join.py"
expect "a two-step dirname fails despite the resolver" 1 "self-derived root" guard
printf 'from fx_engine import project_paths\nopen(".autonomous-team/x")\n' > "$R/fx_engine/join.py"
expect "a cwd-relative path fails despite the resolver" 1 "relative to the working directory" guard
printf 'open(".claude/x")  # fx-message-only: not true\n' > "$R/fx_engine/join.py"
expect "a message-only line passes and is counted" 0 "1 marker(s)" guard
rm "$R/fx_engine/join.py"; track

sh_case() { printf '%s\n' 'p="$(fx_project_root)"' "$@" > "$R/scripts/form.sh"; track; }
for bad in 'cd "$SCRIPT_DIR/.."' 'pushd "$SCRIPT_DIR/.."' 'R="$(dirname "$SCRIPT_DIR")"; : > "$R/.claude/x"'; do
  sh_case "$bad"
  [ "${bad#R=}" = "$bad" ] || sh_case 'R="$(dirname "$SCRIPT_DIR")"' 'cat "$R/.claude/x"'
  expect "a form above the script fails: $bad" 1 "self-derived root" guard
done
sh_case 'ENGINE="$(cd "$SCRIPT_DIR/.." && pwd)"  # fx-engine-owned: the engine tree' 'cat "$ENGINE/.claude/x"'
expect "a marked root is still followed" 1 "self-derived root" guard
sh_case 'cat .autonomous-team/x'
expect "a relative path in shell fails" 1 "relative to the working directory" guard
sh_case 'cd "$p" || exit 1' 'cd "$(fx_project_root)"' 'cat .autonomous-team/x'
expect "a relative path after cd into the project passes" 0 "OK (0 known" guard
rm "$R/scripts/form.sh"; track

echo '1 scripts/clean.sh fixed long ago' > "$L"
expect "a fixed file that stays listed fails" 1 "Lower or remove" guard
printf 'cat .autonomous-team/x\n' > "$R/scripts/clean.sh"
expect "a listed offender passes" 0 "OK (1 known" guard
expect "a list that grew since the base fails" 1 "these lists only shrink" guard --base HEAD
git -C "$R" commit -q -am listed
expect "an unchanged list passes against the base" 0 "compared with HEAD" guard --base HEAD
expect "an unreadable base fails" 1 "cannot read the base ref" guard --base no-such-ref

git -C "$R" mv scripts/clean.sh scripts/moved.sh; echo '1 scripts/moved.sh moved' > "$L"
expect "a git mv of a listed file is not growth" 0 "compared with HEAD" guard --base HEAD
git -C "$R" mv scripts/moved.sh scripts/clean.sh; echo '1 scripts/clean.sh fixed long ago' > "$L"
printf 'cat .claude/y  # fx-engine-owned: ships with it\n' > "$R/scripts/new.sh"; track
expect "a new marker since the base fails" 1 "markers grew from 0 to 1" guard --base HEAD
printf '# rebaseline 1: the guard sees more now\n1 scripts/clean.sh fixed long ago\n' > "$L"
expect "a rebaseline allows it once" 0 "may grow once" guard --base HEAD
git -C "$R" add -A; git -C "$R" commit -q -m rebaselined
printf 'cat .claude/z  # fx-engine-owned: ships with it\n' >> "$R/scripts/new.sh"
expect "the same rebaseline does not allow a second growth" 1 "markers grew from 1 to 2" guard --base HEAD

# CI's path: GITHUB_BASE_REF, fetched from origin.
git clone -q --bare "$R" "$WORK/origin.git"; git -C "$R" remote add origin "$WORK/origin.git"
git -C "$R" branch -q -M main 2>/dev/null; git -C "$WORK/origin.git" branch -q -M main
git -C "$R" checkout -q -- scripts/new.sh
in_ci() { GITHUB_BASE_REF="$1" guard; }
printf 'cat .claude/z\n' > "$R/scripts/grew.sh"; track
printf '# rebaseline 1: the guard sees more now\n1 scripts/clean.sh fixed long ago\n1 scripts/grew.sh new\n' > "$L"
expect "in CI a grown list fails" 1 "grew from 0 to 1" in_ci main
expect "in CI an unfetchable base fails" 1 "cannot fetch the base branch" in_ci no-such-branch

echo "=== installed_text_paths ==="
P="$WORK/proj"; K="$WORK/known"
mkdir -p "$P/.claude/agents" "$P/scripts/lib" "$P/fx_engine"
: > "$P/scripts/lib/a.sh"; : > "$P/fx_engine/mod.py"; : > "$P/CLAUDE.md"; : > "$K"
texts() { python3 "$SRC/tests/installed_text_paths.py" "$P" 1 "$K"; }
card() { printf '%s\n' "$@" > "$P/.claude/agents/x.md"; }
card 'run scripts/lib/a.sh, ./scripts/lib/a.sh, **scripts/lib/a.sh** and python3 -m fx_engine.mod' \
     'fx_engine/mod.function and scripts/lib/*.sh'
expect "names that exist pass" 0 "0 known misses" texts
for bad in './scripts/no.sh' '$ROOT/scripts/no.sh' '<project>/scripts/no.sh' '**scripts/no.sh**' \
           'python3 -m fx_engine.gone' 'fx_engine/mod.sh'; do
  card "run scripts/lib/a.sh then $bad"
  expect "a missing name fails: $bad" 1 "missing from a layout 1 install" texts
done
card 'run scripts/lib/a.sh'; echo '1 1 .claude/agents/x.md was broken once' > "$K"
expect "a fixed doc that stays listed fails" 1 "lower or remove" texts

echo ""
echo "layout 2 guards: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
