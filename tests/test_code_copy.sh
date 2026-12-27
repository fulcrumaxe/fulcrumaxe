#!/usr/bin/env bash
# tests/test_code_copy.sh -- two-repository mode: the plans repository's copy of
# the code follows the code repository (scripts/lib/code_copy.py).
#
# Two local bare repositories and a scratch project. No network, no gh.
# HARD RULE: no `claude`, no /loop.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COPY="$REPO_ROOT/scripts/lib/code_copy.py"
T="$(mktemp -d "${TMPDIR:-/tmp}/code-copy.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1: want [$2] got [$3]"; fi; }

export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME"
git config --global user.name t
git config --global user.email t@example.invalid
git config --global init.defaultBranch main

git init -q --bare "$T/acme/plans.git"
git init -q --bare "$T/acme/code.git"
git init -q "$T/code"
git -C "$T/code" remote add origin "$T/acme/code.git"

# The code repository: one commit holding what the folder holds.
code_commit() {
  git -C "$T/code" add -A && git -C "$T/code" commit -qm "$1" && git -C "$T/code" push -q origin HEAD:main
}
mkdir -p "$T/code/src" "$T/code/.github/workflows" "$T/code/.claude"
echo one >"$T/code/src/app.txt"
echo gone >"$T/code/src/old.txt"
echo spaced >"$T/code/a file.txt"
echo broken >"$T/code/"$'two\nlines.txt'
ln -s /etc/hostname "$T/code/link"
echo code-side >"$T/code/CLAUDE.md"
echo code-side >"$T/code/.claude/card.md"
echo "on: push" >"$T/code/.github/workflows/ci.yml"
echo template >"$T/code/.github/template.md"
echo readme >"$T/code/README.md"
code_commit start

# The plans repository: the project's own files, and no shared history.
P="$T/project"
git init -q "$P"
git -C "$P" remote add origin "$T/acme/plans.git"
git -C "$P" remote add code-plane "$T/acme/code.git"
mkdir -p "$P/.autonomous-team"
printf '{"layout": 2}' >"$P/.autonomous-team/engine-install.json"
printf '{"repo": "acme/plans", "code_repo": "acme/code", "code_copy": true}' >"$P/.autonomous-team/config.json"
echo plans-side >"$P/CLAUDE.md"
echo roadmap >"$P/roadmap.md"
echo different >"$P/README.md"
git -C "$P" add -A && git -C "$P" commit -qm plans && git -C "$P" push -q origin HEAD:main
git -C "$P" fetch -q origin

copy() { python3 -I "$COPY" "$P" "$@" >"$T/out.log" 2>&1; RC=$?; }
plans() { git -C "$T/acme/plans.git" "$@"; }
head_of_plans() { plans rev-parse main; }
show() { plans show "main:$1" 2>/dev/null || echo "<none>"; }
mode() { plans ls-tree main -- "$1" | cut -d' ' -f1; }
folder() { (cd "$P" && find . -path ./.git -prune -o -type f -print0 | sort -z | xargs -0 sha256sum; git status --porcelain; git rev-parse HEAD); }
pull() { git -C "$P" pull -q --ff-only origin main >/dev/null 2>&1; }

echo "--- the first copy stops at a file that differs ---"
before="$(head_of_plans)"
copy
check "it fails" 1 "$RC"
grep -q "'README.md'" "$T/out.log" && ok "and names the file" || bad "no name: $(cat "$T/out.log")"
grep -q "run this again" "$T/out.log" && ok "and says what to do" || bad "no instruction"
check "nothing was pushed" "$before" "$(head_of_plans)"

echo "--- the first copy ---"
echo readme >"$P/README.md"
git -C "$P" commit -qam "same readme" && git -C "$P" push -q origin HEAD:main
echo unsaved >"$P/notes.txt"
echo changed >>"$P/roadmap.md"
before="$(folder)"
copy
check "it succeeds" 0 "$RC"
check "the project folder is not touched" "$before" "$(folder)"
check "a file" one "$(show src/app.txt)"
check "a name with a space" spaced "$(show 'a file.txt')"
check "a name with a line break" broken "$(show $'two\nlines.txt')"
check "a link stays a link" 120000 "$(mode link)"
check "and is not followed" /etc/hostname "$(show link)"
check "the plans CLAUDE.md wins" plans-side "$(show CLAUDE.md)"
check "the code's .claude is left out" "<none>" "$(show .claude/card.md)"
check "workflows are left out" "<none>" "$(show .github/workflows/ci.yml)"
check "the rest of .github is copied" template "$(show .github/template.md)"
check "a plans-only file stays" roadmap "$(show roadmap.md)"
check "the commit says what it copied" "Code-Copy-Of: $(git -C "$T/code" rev-parse HEAD)" \
  "$(plans log -1 --format=%B main | grep '^Code-Copy-Of:')"
# The person's own unsaved change stays; the copy arrives with an ordinary pull.
git -C "$P" show HEAD:roadmap.md >"$P/roadmap.md"
pull && ok "git pull brings it" || bad "pull failed: $(git -C "$P" status --short)"

echo "--- after a merge in the code repository ---"
echo two >"$T/code/src/app.txt"
git -C "$T/code" mv src/old.txt "$T/code/archived.txt"
code_commit merge
copy --behind
check "behind is not an error" 0 "$RC"
check "one line says it is behind" 1 "$(grep -c 'is behind' "$T/out.log")"
check "and nothing else" 1 "$(wc -l <"$T/out.log")"
copy
check "the copy succeeds" 0 "$RC"
check "the change arrives" two "$(show src/app.txt)"
check "a removed file goes" "<none>" "$(show src/old.txt)"
check "a moved file arrives" gone "$(show archived.txt)"
copy --behind
check "up to date says nothing" "" "$(cat "$T/out.log")"
before="$(head_of_plans)"
copy
check "a second run adds no commit" "$before" "$(head_of_plans)"

echo "--- a change made by hand in the plans repository ---"
pull
echo by-hand >"$P/src/app.txt"
git -C "$P" commit -qam "by hand" && git -C "$P" push -q origin HEAD:main
echo three >"$T/code/src/app.txt"
code_commit again
before="$(head_of_plans)"
copy
check "it stops" 1 "$RC"
grep -q "'src/app.txt'" "$T/out.log" && ok "naming the file" || bad "no name: $(cat "$T/out.log")"
check "and changes nothing" "$before" "$(head_of_plans)"

echo "--- the project's own tests can read the code repository's workflow files ---"
# The engine in its installed place, and a builder's worktree of the plans repository.
git -C "$P" reset -q --hard origin/main
mkdir -p "$P/.fulcrumaxe/engine"
cp -r "$REPO_ROOT/scripts" "$REPO_ROOT/fx_engine" "$P/.fulcrumaxe/engine/"
echo '/.fulcrumaxe/' >>"$P/.git/info/exclude"
printf '{"repo": "acme/plans", "code_repo": "acme/code", "code_copy": true, "tests": {"command": ["cat", ".github/workflows/ci.yml"]}}' \
  >"$P/.autonomous-team/config.json"
echo three >"$P/src/app.txt" # the hand change above, undone
git -C "$P" add -f .autonomous-team/engine-install.json .autonomous-team/config.json src/app.txt
git -C "$P" commit -qm installed && git -C "$P" push -q origin HEAD:main
W="$T/builder"
git -C "$P" worktree add -q --detach "$W"
preflight() { (cd "$W" && bash "$P/.fulcrumaxe/engine/scripts/preflight-fast.sh") >"$T/pre.log" 2>&1; RC=$?; }
in_w() { cat "$W/.github/workflows/$1" 2>/dev/null || echo "<none>"; }

preflight
check "preflight passes" 0 "$RC"
[[ "$RC" == 0 ]] || tail -15 "$T/pre.log"
check "the file is the code repository's" "on: push" "$(in_w ci.yml)"
check "git does not see it" "" "$(git -C "$W" status --porcelain)"
git -C "$W" add -A
check "nor does git add take it" "" "$(git -C "$W" diff --cached --name-only)"
echo "on: pull_request" >"$T/code/.github/workflows/ci.yml"
echo "on: push" >"$T/code/.github/workflows/extra.yml"
code_commit workflows
preflight
check "an unchanged file follows the code repository" "on: pull_request" "$(in_w ci.yml)"
echo "on: mine" >"$W/.github/workflows/ci.yml"
git -C "$T/code" rm -q .github/workflows/extra.yml
code_commit no-extra
preflight
check "the builder's own change is kept and tested" "on: mine" "$(in_w ci.yml)"
grep -q "ci.yml' differs from the code repository" "$T/pre.log" && ok "and said" || bad "no word: $(cat "$T/pre.log")"
check "a workflow gone from the code goes" "<none>" "$(in_w extra.yml)"
copy
check "the copy still succeeds" 0 "$RC"
[[ "$RC" == 0 ]] || cat "$T/out.log"
check "and the plans repository has no workflow file" "" "$(plans ls-tree -r --name-only main -- .github/workflows)"

grep -q "name it when you publish (.github/workflows/ci.yml=" "$T/pre.log" \
  && ok "the builder is told to name it" || bad "not told: $(cat "$T/pre.log")"
check "and the last line names it" 1 "$(tail -1 "$T/pre.log" | grep -c 'workflow-kept=.github/workflows/ci.yml')"

# What the cleaners ask before they remove a worktree.
extras() { bash -c 'source "$1"; own_folder_ignored_extras "$2"' _ "$REPO_ROOT/scripts/lib/own-folder.sh" "$1"; }
out="$(extras "$W")"; rc=$?
check "a changed workflow keeps the worktree" "1 .github/workflows/ci.yml" "$rc $out"
rm "$W/.github/workflows/ci.yml"
preflight
out="$(extras "$W")"; rc=$?
check "the files as put there do not" "0 " "$rc $out"

# A second worktree that has something there before its first preflight.
W2="$T/builder2"
git -C "$P" worktree add -q --detach "$W2"
preflight2() { (cd "$W2" && timeout -k 3 25 bash "$P/.fulcrumaxe/engine/scripts/preflight-fast.sh") >"$T/pre.log" 2>&1; RC=$?; }
echo "on: release" >"$T/code/.github/workflows/release.yml" # a name no preflight has seen
code_commit release
mkdir -p "$W2/.github/workflows"
echo "on: mine" >"$W2/.github/workflows/release.yml"
echo "on: new" >"$W2/.github/workflows/new.yml"
preflight2
git -C "$W2" add -A
check "one there before preflight is not taken by git add -A; a new one stays visible" \
  ".github/workflows/new.yml" "$(git -C "$W2" diff --cached --name-only)"
grep -q "'.github/workflows/new.yml' is not in the code repository" "$T/pre.log" \
  && ok "and that is said" || bad "no word: $(cat "$T/pre.log")"
git -C "$W2" reset -q; rm "$W2/.github/workflows/new.yml"

records="$(git -C "$W2" rev-parse --absolute-git-dir)/fulcrumaxe-workflows.json"
echo '[1]' >"$records"
preflight2
check "a record that is not an object is as good as none" "0 0" "$RC $(grep -c Traceback "$T/pre.log")"
echo precious >"$T/outside"
up="$(realpath --relative-to="$W2/.github/workflows" "$T/outside")"
printf '{".github/workflows/%s": "%s"}' "$up" "$(git hash-object "$T/outside")" >"$records"
preflight2
check "a recorded name that leads elsewhere is not followed" precious "$(cat "$T/outside" 2>/dev/null)"

mkdir -p "$T/code/.github/workflows/sub"
echo x >"$T/code/.github/workflows/sub/inner.yml"
echo x >"$T/code/.github/workflows/spaced.yml "
code_commit odd-names
preflight2
check "only plain names directly under the folder are written" "ci.yml release.yml" \
  "$(ls -A "$W2/.github/workflows" | tr '\n' ' ' | sed 's/ $//')"

check "the worktree has no .gitignore of its own yet" "" "$(ls "$W2/.gitignore" 2>/dev/null)"
echo '!*.yml' >"$W2/.gitignore"
rm "$W2/.github/workflows/ci.yml"
preflight2
check "a rule that un-ignores them stops preflight" 1 "$RC"
grep -q "git would not ignore" "$T/pre.log" && ok "saying why" || bad "no sentence: $(cat "$T/pre.log")"
check "and nothing is written" "<none>" "$(cat "$W2/.github/workflows/ci.yml" 2>/dev/null || echo "<none>")"
rm "$W2/.gitignore"

rm -f "$W2/.github/workflows/ci.yml"
mkfifo "$W2/.github/workflows/ci.yml"
preflight2
check "a named pipe is refused, not read" 1 "$RC"
grep -q "is not a plain file" "$T/pre.log" && ok "saying so" || bad "rc=$RC $(cat "$T/pre.log")"
rm "$W2/.github/workflows/ci.yml"

# Another fetch holds the ref's lock for a moment, just as the code has moved.
echo "on: later" >"$T/code/.github/workflows/ci.yml"
code_commit later
lock="$P/.git/refs/remotes/code-plane/main.lock"
: >"$lock"
(sleep 2; rm -f "$lock") &
preflight2
wait
check "a moment's ref lock is waited out" "0 on: later" "$RC $(cat "$W2/.github/workflows/ci.yml")"
git -C "$P" worktree remove --force "$W2"

git -C "$P" config remote.code-plane.url "$T/nowhere/acme/code.git"
preflight
check "files that cannot be fetched fail preflight" 1 "$RC"
grep -q "could not be put into" "$T/pre.log" && grep -q "then repeat:" "$T/pre.log" \
  && ok "saying what to do" || bad "no sentence: $(cat "$T/pre.log")"
git -C "$P" config remote.code-plane.url "$T/acme/code.git"
git -C "$P" worktree remove --force "$W"
pull

echo "--- publishing a planning file is refused ---"
git -C "$P" reset -q --hard origin/main
echo three >"$P/src/app.txt"
mkdir -p "$P/docs" && echo plan >"$P/docs/plan.md"
git -C "$P" add -A src docs && git -C "$P" commit -qm "a plan, and the hand change undone" && git -C "$P" push -q origin HEAD:main
pull
echo "/mine" >>"$P/.autonomous-team/plane-overlay.txt"
git -C "$P" commit -qm "my own line" .autonomous-team/plane-overlay.txt && git -C "$P" push -q origin HEAD:main
copy
check "the copy succeeds" 0 "$RC"
show .autonomous-team/plane-overlay.txt >"$T/overlay.txt"
check "a line added by hand stays" 1 "$(grep -cx '/mine' "$T/overlay.txt")"
check "nothing is listed twice" "" "$(sort "$T/overlay.txt" | uniq -d)"
check "a copied file is not listed" 0 "$(grep -cx '/src/app.txt' "$T/overlay.txt")"
publish() { bash -c 'source "$1"; _cpp_check_overlay build "$2" "$3"' _ "$REPO_ROOT/scripts/lib/code-plane-pr.sh" "$T/overlay.txt" "$1" >/dev/null 2>&1; echo $?; }
for f in roadmap.md docs/plan.md CLAUDE.md .autonomous-team/config.json .claude/new.md; do
  check "$f is refused" 5 "$(publish "$f")"
done
check "a call with the old arguments is refused" 2 \
  "$(bash -c 'source "$1"; _cpp_check_overlay "$2" "CLAUDE.md=x"' _ "$REPO_ROOT/scripts/lib/code-plane-pr.sh" "$T/overlay.txt" >/dev/null 2>&1; echo $?)"
check "code is not" 0 "$(publish src/app.txt)"
check "nor is a workflow file of the code" 0 "$(publish .github/workflows/ci.yml)"

echo "--- an address that is not the configured repository ---"
for pair in "origin:$T/acme/code.git" "code-plane:$T/acme/plans.git"; do
  remote="${pair%%:*}"
  was="$(git -C "$P" config "remote.$remote.url")"
  git -C "$P" config "remote.$remote.pushurl" "${pair#*:}"
  before="$(head_of_plans) $(git -C "$T/acme/code.git" rev-parse main)"
  copy
  check "$remote pushing elsewhere stops it" 1 "$RC"
  grep -q "git remote $remote " "$T/out.log" && ok "naming the remote" || bad "no name: $(cat "$T/out.log")"
  check "and nothing is pushed" "$before" "$(head_of_plans) $(git -C "$T/acme/code.git" rev-parse main)"
  git -C "$P" config --unset "remote.$remote.pushurl"
  check "the address is as before" "$was" "$(git -C "$P" config "remote.$remote.url")"
done

echo "--- two repositories without the switch ---"
printf '{"repo": "acme/plans", "code_repo": "acme/code"}' >"$P/.autonomous-team/config.json"
echo four >"$T/code/src/app.txt"
code_commit four
before="$(head_of_plans)"
copy
check "succeeds" 0 "$RC"
check "nothing is pushed, although the code moved on" "$before" "$(head_of_plans)"
check "one line" 1 "$(wc -l <"$T/out.log")"
copy --behind
check "and nothing at the start of the day" "" "$(cat "$T/out.log")"

echo "--- not a two-repository project ---"
printf '{"repo": "acme/plans"}' >"$P/.autonomous-team/config.json"
copy
check "does nothing" "0 " "$RC $(cat "$T/out.log")"

echo "--- what the code repository ignores, the plans repository ignores ---"
git init -q --bare "$T/ig/plans.git"
git init -q --bare "$T/ig/code.git"
C="$T/ig-code"; Q="$T/ig-project"
git init -q "$C"
git -C "$C" remote add origin "$T/ig/code.git"
ig_commit() { git -C "$C" add -A && git -C "$C" commit -qm "$1" && git -C "$C" push -q origin HEAD:main; }
mkdir -p "$C/desktop"
printf '.data/\n!audit.jsonl\n.claude/\n' >"$C/.gitignore"
echo 'dist/' >"$C/desktop/.gitignore"
echo app >"$C/desktop/app.txt"
ig_commit start

git init -q "$Q"
git -C "$Q" remote add origin "$T/ig/plans.git"
git -C "$Q" remote add code-plane "$T/ig/code.git"
echo about >"$Q/ABOUT.md"
git -C "$Q" add -A && git -C "$Q" commit -qm plans && git -C "$Q" push -q origin HEAD:main
git -C "$Q" fetch -q origin
# As the installer leaves it: not committed yet, a line of the person's own.
mkdir -p "$Q/.autonomous-team" "$Q/.claude"
printf '{"layout": 2}' >"$Q/.autonomous-team/engine-install.json"
printf '{"repo": "ig/plans", "code_repo": "ig/code", "code_copy": true}' >"$Q/.autonomous-team/config.json"
echo card >"$Q/.claude/card.md"
{ echo '/mine.txt'; cat "$REPO_ROOT/loop-bootstrap/templates/.gitignore.template"; } >"$Q/.gitignore"

ig_copy() { python3 -I "$COPY" "$Q" >"$T/out.log" 2>&1; RC=$?; }
ig_pull() { git -C "$Q" pull -q --ff-only origin main >/dev/null 2>&1; }
ig_add() { git -C "$Q" add -A && git -C "$Q" diff --cached --name-only; }
block() { grep -c '^# >>> fulcrumaxe: ignored by the code repository' "$Q/.gitignore"; }

ig_copy
check "the first copy succeeds" 0 "$RC"
check "the folder's file has the block" 1 "$(block)"
ig_pull && ok "git pull still works" || bad "pull failed: $(git -C "$Q" pull --ff-only origin main 2>&1)"
check "a nested ignore file comes with the copy" 'dist/' "$(cat "$Q/desktop/.gitignore" 2>/dev/null)"
mkdir -p "$Q/.data" "$Q/desktop/dist"
echo key >"$Q/.data/key"; echo built >"$Q/desktop/dist/out"; echo row >"$Q/audit.jsonl"; echo mine >"$Q/mine.txt"
ig_add >"$T/staged.txt"
check "nothing of .data is staged" 0 "$(grep -c '^\.data/' "$T/staged.txt")"
check "nor build output" 0 "$(grep -c '^desktop/dist/' "$T/staged.txt")"
check "a ! line of the code does not switch off an engine rule" 0 "$(grep -cx 'audit.jsonl' "$T/staged.txt")"
check "nor does a code rule hide the plans repository's own files" 1 "$(grep -cx '.claude/card.md' "$T/staged.txt")"
check "the person's line still holds" 0 "$(grep -cx 'mine.txt' "$T/staged.txt")"
# What a day of work leaves behind is not staged either.
left=(.claude/worktrees/agent-1/x .autonomous-team/worktrees.json .autonomous-team/worktrees.json.lock
  .autonomous-team/kpi.json .autonomous-team/.last-jsonl-sweep .autonomous-team/.last-jsonl-sweep.log
  .autonomous-team/orphan-diff-nudge-state.json)
for f in "${left[@]}"; do mkdir -p "$Q/$(dirname "$f")" && echo run >"$Q/$f"; done
ig_add >"$T/staged.txt"
check "runtime files of a working day are not staged" "" "$(printf '%s\n' "${left[@]}" | grep -Fxf - "$T/staged.txt")"
git -C "$Q" commit -qm install && git -C "$Q" push -q origin HEAD:main

printf '.data/\n.vercel/\n' >"$C/.gitignore"
ig_commit more
ig_copy
check "a later copy succeeds" 0 "$RC"
ig_pull && ok "and pulls" || bad "pull failed: $(git -C "$Q" status --short)"
mkdir -p "$Q/.vercel"; echo id >"$Q/.vercel/project.json"
check "a new rule of the code holds" "" "$(ig_add | grep '^\.vercel/')"
check "still one block" 1 "$(block)"
check "the person's line survives" 1 "$(grep -cx '/mine.txt' "$Q/.gitignore")"
check "the engine's block survives" 1 "$(grep -c 'AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_START' "$Q/.gitignore")"
before="$(git -C "$T/ig/plans.git" rev-parse main)"
ig_copy
check "a second run adds no commit" "$before" "$(git -C "$T/ig/plans.git" rev-parse main)"
check "the file is never published" 1 \
  "$(git -C "$T/ig/plans.git" show main:.autonomous-team/plane-overlay.txt | grep -cx '/.gitignore')"

# An edit in progress: the block goes into the folder's file, not past it.
echo '/other.txt' >>"$Q/.gitignore"
printf '.data/\n.cache/\n' >"$C/.gitignore"
ig_commit cache
ig_copy
check "with an edit in progress it succeeds" 0 "$RC"
check "the edit stays" 1 "$(grep -cx '/other.txt' "$Q/.gitignore")"
check "and the new rule is there" 1 "$(grep -cx '.cache/' "$Q/.gitignore")"

git -C "$C" mv .gitignore ignore.old
ig_commit none
git -C "$Q" checkout -q -- .gitignore
ig_copy
ig_pull
check "a code repository without one takes the block away" "0 1" "$(block) $(grep -cx '/mine.txt' "$Q/.gitignore")"

echo ""
echo "code copy: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
