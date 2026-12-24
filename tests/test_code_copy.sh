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
echo broken >"$T/code/$'two\nlines.txt'"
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
publish() { bash -c 'source "$1"; _cpp_check_overlay "$2" "$3=x"' _ "$REPO_ROOT/scripts/lib/code-plane-pr.sh" "$T/overlay.txt" "$1" >/dev/null 2>&1; echo $?; }
for f in roadmap.md docs/plan.md CLAUDE.md .autonomous-team/config.json .claude/new.md; do
  check "$f is refused" 5 "$(publish "$f")"
done
check "code is not" 0 "$(publish src/app.txt)"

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

echo ""
echo "code copy: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
