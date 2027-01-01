#!/usr/bin/env bash
# tests/test_plane_open.sh — code-plane-pr.sh open in a project that mirrors:
# the pull request, fix rounds, stacking and the move onto main after the parent
# merged. A throwaway repository, a bare one as the public side, invented rules
# and a stand-in gh that keeps its pull requests in a file.
set -u

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
unset AUTONOMOUS_TEAM_CONFIG CODE_PLANE_REMOTE_OVERRIDE

PASS=0
FAIL=0
OUT=""
_ok() { PASS=$((PASS + 1)); echo "PASS: $1"; }
_no() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; echo "      $2"; }
_assert_eq() { if [[ "$2" == "$3" ]]; then _ok "$1"; else _no "$1" "expected '$2', got '$3' :: $OUT"; fi; }
_assert_contains() { if [[ "$3" == *"$2"* ]]; then _ok "$1"; else _no "$1" "missing '$2' in: $3"; fi; }

word="zebra""crossing"
ON='{"plane_mirror": true, "repo": "acme/plans", "code_repo": "acme/public", "plane_mirror_host": "local"}'

W="$TMP/w"
mkdir -p "$W/scripts/lib" "$W/scripts/ci" "$W/open-source" "$W/.autonomous-team" "$W/apps" "$TMP/bin"
cp "$SRC/scripts/check-forbidden-identifiers.sh" "$W/scripts/"
cp "$SRC"/scripts/lib/{code-plane-pr,plane-open,plane-build,plane-scan,plane-parity,project-root,repo-resolve,fx-paths,identity-resolve,identifier-rules-resolve}.sh "$W/scripts/lib/"
{
  echo 'NO_IDENTITIES=declared'
  echo '=== FORBIDDEN_PATTERNS_START ==='
  echo "$word"
  echo '=== FORBIDDEN_PATTERNS_END ==='
} >"$W/open-source/IDENTIFIER-RULES.txt"
config() { printf '%s\n' "$1" >"$W/.autonomous-team/config.json"; }
config "$ON"
printf 'private/\tT\n' >"$W/scripts/ci/publish-denylist.local"
printf 'one\ntwo\nthree\n' >"$W/apps/a.txt"
git -C "$W" init -q -b main
git -C "$W" add apps
git -C "$W" commit -qm public
BASE="$(git -C "$W" rev-parse HEAD)"
git -C "$W" update-ref refs/remotes/origin/main "$BASE"  # a default branch to ask
PUB="$TMP/acme/public.git"
git init -q --bare -b main "$PUB"
git -C "$W" push -q "$PUB" "$BASE:refs/heads/main"
git -C "$W" remote add code-plane "$PUB"

# The stand-in: one row per pull request, "number head base state".
export GH_ROWS="$TMP/rows" GH_LOG="$TMP/gh.log" GH_PUB="$PUB"
: >"$GH_ROWS"
: >"$GH_LOG"
cat >"$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
verb="$2"
number=""
[[ "$verb" != edit ]] || number="$3"
head="" base="" state="" field="" filtered=no
[[ "$*" != *"isCrossRepository == false"* ]] || filtered=yes
while [[ $# -gt 0 ]]; do
  case "$1" in
    --head) head="$2"; shift ;;
    --base) base="$2"; shift ;;
    --state) state="$2"; shift ;;
    --json) field="${2#*,}"; shift ;;
  esac
  shift
done
case "$verb" in
  list)
    # A fifth column is the head a pull request had; without it (or "-"), the
    # branch's. A sixth marks a fork's, which a same-repository filter drops.
    while read -r n h b s x f; do
      [[ "$x" != - ]] || x=""
      [[ -z "$f" || "$filtered" != yes ]] || continue
      [[ -z "$head" || "$h" == "$head" ]] || continue
      [[ -z "$base" || "$b" == "$base" ]] || continue
      [[ -z "$state" || "$s" == "$state" ]] || continue
      case "$field" in
        number) echo "$n" ;;
        baseRefName) echo "$b" ;;
        headRefOid) if [[ -n "$x" ]]; then echo "$x"; else git -C "$GH_PUB" rev-parse "refs/heads/$h"; fi ;;
      esac
      [[ "$field" == headRefOid && "$s" == merged ]] || break
    done <"$GH_ROWS" ;;
  create)
    [[ -z "${GH_FAIL_CREATE:-}" ]] || { echo "gh: create failed" >&2; exit 1; }
    n=$(($(wc -l <"$GH_ROWS") + 1))
    echo "$n $head $base open" >>"$GH_ROWS"
    echo "https://example.test/pull/$n" ;;
  edit)
    awk -v n="$number" -v b="$base" '$1 == n { $3 = b } { print }' "$GH_ROWS" >"$GH_ROWS.new"
    mv "$GH_ROWS.new" "$GH_ROWS" ;;
esac
EOF
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

file() { printf '%b' "$2" >"$TMP/$1"; printf '%s' "$TMP/$1"; }
BODY="$(file body 'What it does.\n')"
# open <branch> <args...> — RC, OUT (stderr) and SAID (stdout).
open() {
  RC=0
  SAID="$(cd "$W" && bash scripts/lib/code-plane-pr.sh open --branch "$1" --title "${T:-Change}" --body-file "${BF:-$BODY}" \
    --skip-guards test "${@:2}" 2>"$TMP/err")" || RC=$?
  OUT="$(cat "$TMP/err") $SAID"
}
tip() { git -C "$PUB" rev-parse -q --verify "refs/heads/$1" || echo none; }
show() { git -C "$PUB" show "refs/heads/$1:$2" 2>/dev/null | tr '\n' ' '; }
row() { awk -v n="$1" '$1 == n { print $2 " " $3 " " $4 }' "$GH_ROWS"; }
creates() { grep -c '^pr create' "$GH_LOG"; }

# ── a pull request and a fix round ───────────────────────────────────────────
one="apps/a.txt=$(file parent 'ONE\ntwo\nthree\n')"
open parent --no-base-gap "$one"
_assert_eq "open: succeeds" "0" "$RC"
_assert_eq "open: prints the pull request" "https://example.test/pull/1" "$SAID"
_assert_eq "open: against main" "parent main open" "$(row 1)"
_assert_eq "open: one commit on the public main" "$BASE" "$(git -C "$PUB" rev-parse parent^)"
T="about $word" open other --no-base-gap "$one"
_assert_eq "open: a title that fails the scan" "5" "$RC"
BF="$(file bad "$word\n")" open other --no-base-gap "$one"
_assert_eq "open: a body that fails the scan" "5" "$RC"
_assert_eq "open: nothing was pushed" "none" "$(tip other)"
_assert_eq "open: and nothing opened" "1" "$(creates)"
open parent --no-base-gap --force "apps/a.txt=$(file parent 'ONE\nTWO\nthree\n')"
_assert_eq "fix: succeeds" "0" "$RC"
_assert_eq "fix: prints the open number" "1" "$SAID"
_assert_eq "fix: the branch moved" "ONE TWO three " "$(show parent apps/a.txt)"
_assert_eq "fix: no second pull request" "1" "$(creates)"
open parent "$one"
_assert_eq "open: without --base-ref or --no-base-gap" "2" "$RC"

# ── stacked ──────────────────────────────────────────────────────────────────
printf 'x\n' >"$TMP/new"
open child --stack-on nobody --no-base-gap "apps/b.txt=$TMP/new"
_assert_eq "stack: a parent without a pull request is refused" "7" "$RC"
git -C "$PUB" update-ref refs/heads/loose "$BASE"
open child --stack-on loose --no-base-gap "apps/b.txt=$TMP/new"
_assert_eq "stack: a branch without a pull request too" "1" "$RC"
_assert_contains "stack: says so" "not the head branch of an open pull request" "$OUT"
open child --stack-on parent --no-base-gap "apps/a.txt=$(file c 'mine\n')"
_assert_eq "stack: a file the parent changed counts as diverged" "3" "$RC"
open child --stack-on parent --no-base-gap "apps/b.txt=$TMP/new"
_assert_eq "stack: succeeds" "0" "$RC"
_assert_eq "stack: opened against the parent" "child parent open" "$(row 2)"
_assert_eq "stack: built on the parent's tip" "$(tip parent)" "$(git -C "$PUB" rev-parse child^)"

# The parent moves; the child is rebuilt on it.
open parent --no-base-gap --force "apps/a.txt=$(file parent 'ONE\nTWO\nTHREE\n')"
open child --stack-on parent --no-base-gap --force "apps/b.txt=$TMP/new"
_assert_eq "stack: rebuilt on the moved parent" "$(tip parent)" "$(git -C "$PUB" rev-parse child^)"
RC=0; OUT="$(cd "$W" && bash scripts/lib/code-plane-pr.sh push --remote code-plane --branch child --commit "$(tip child)" --stack-on loose --skip-guards test 2>&1)" || RC=$?
_assert_eq "stack: push refuses another parent" "1" "$RC"

# ── onto main ────────────────────────────────────────────────────────────────
OLD_PARENT="$(git -C "$PUB" rev-parse parent)"
git -C "$W" fetch -q code-plane
open child --rebase-onto-main --force --base-ref "$OLD_PARENT" "apps/b.txt=$TMP/new"
_assert_eq "rebase: refused while the parent is open" "2" "$RC"
_assert_contains "rebase: says why" "has not merged" "$OUT"
open parent --rebase-onto-main --force --base-ref "$BASE" "apps/b.txt=$TMP/new"
_assert_eq "rebase: a branch others are based on is not moved" "2" "$RC"
# Squash merge of the parent.
git -C "$W" read-tree "$OLD_PARENT"
MERGED="$(git -C "$W" commit-tree "$(git -C "$W" write-tree)" -p "$BASE" -m 'parent, squashed')"
git -C "$W" push -q "$PUB" "$MERGED:refs/heads/main"
sed -i 's/^1 parent main open$/1 parent main merged/' "$GH_ROWS"
open child --rebase-onto-main --force --base-ref "$OLD_PARENT" "apps/b.txt=$TMP/new"
_assert_eq "rebase: succeeds after the merge" "0" "$RC"
_assert_eq "rebase: on the new main" "$MERGED" "$(git -C "$PUB" rev-parse child^)"
_assert_eq "rebase: the base is main now" "child main open" "$(row 2)"
_assert_eq "rebase: the parent's change stays" "ONE TWO THREE " "$(show child apps/a.txt)"

# stacked <parent> <child> — the parent adds a line, the child changes that line.
stacked() {
  open "$1" --no-base-gap "apps/a.txt=$(file p 'ONE\nTWO\nTHREE\nfour\n')"
  git -C "$W" fetch -q code-plane
  open "$2" --stack-on "$1" --base-ref "$(tip "$1")" "apps/a.txt=$(file c 'ONE\nTWO\nTHREE\nFOUR\n')"
}
# squashed <branch> — the public main becomes <branch>'s tree, as one commit.
squashed() {
  git -C "$W" fetch -q code-plane
  git -C "$W" read-tree "$(tip "$1")"
  MERGED="$(git -C "$W" commit-tree "$(git -C "$W" write-tree)" -p "$(tip main)" -m "$1, squashed")"
  git -C "$W" push -q "$PUB" "$MERGED:refs/heads/main"
  sed -i "s/^\([0-9]*\) $1 main open\$/\1 $1 main merged/" "$GH_ROWS"
}

# A child that edits its parent's line, moved onto main after the squash merge.
stacked p2 c2
_assert_eq "edit: stacked" "0" "$RC"
OLD_PARENT="$(tip p2)"
squashed p2
open c2 --rebase-onto-main --force --base-ref "$OLD_PARENT" "apps/a.txt=$TMP/c"
_assert_eq "edit: moved onto main" "0" "$RC"
_assert_eq "edit: the child's line is kept" "ONE TWO THREE FOUR " "$(show c2 apps/a.txt)"
_assert_eq "edit: one commit on the new main" "$MERGED" "$(git -C "$PUB" rev-parse c2^)"
_assert_eq "edit: the parent's commit is not called an addition" "" "$(grep 'commits (newest' "$TMP/err")"
git -C "$PUB" update-ref refs/heads/main "$BASE"

# An older pull request with the parent's branch name, merged, proves nothing.
stacked p3 c3
echo "90 p3 main merged $BASE" >>"$GH_ROWS"
open c3 --rebase-onto-main --force --base-ref "$(tip p3)" "apps/a.txt=$TMP/c"
_assert_eq "same name: the open parent is not taken for merged" "2" "$RC"
_assert_contains "same name: says so" "has not merged" "$OUT"

# Somebody adds a commit to the child, and the parent is rebuilt.
stacked p4 c4
git -C "$W" fetch -q code-plane
WEB="$(git -C "$W" commit-tree "$(tip c4)^{tree}" -p "$(tip c4)" -m 'from the web')"
git -C "$W" push -q "$PUB" "$WEB:refs/heads/c4"
open p4 --no-base-gap --force "apps/a.txt=$(file p 'ONE\nTWO\nTHREE\nfour\nfive\n')"
git -C "$W" fetch -q code-plane
open c4 --stack-on p4 --base-ref "$(tip p4)" --force "apps/a.txt=$(file c 'ONE\nTWO\nTHREE\nFOUR\nfive\n')"
_assert_eq "web: nothing is overwritten" "1" "$RC"
_assert_contains "web: the added commit is named" "holds 2 commits (newest ${WEB:0:12})" "$OUT"
_assert_eq "web: the branch is untouched" "$WEB" "$(tip c4)"

# The pull request cannot be opened after the push.
GH_FAIL_CREATE=1 open p5 --no-base-gap "apps/b.txt=$TMP/new"
_assert_eq "create fails: not a success" "1" "$RC"
_assert_contains "create fails: says how to finish" "run the same command with --force" "$OUT"
open p5 --no-base-gap --force "apps/b.txt=$TMP/new"
_assert_eq "create fails: and that finishes it" "0" "$RC"
MERGED="$(tip main)"

# A fork's pull request based on the child: the child is not moved.
stacked p6 c6
squashed p6
echo "91 their-branch c6 open - fork" >>"$GH_ROWS"
open c6 --rebase-onto-main --force --base-ref "$(tip p6)" "apps/a.txt=$TMP/c"
_assert_eq "fork: a branch that is a base is not moved" "2" "$RC"
_assert_contains "fork: names the pull request" "pull request #91" "$OUT"
git -C "$PUB" update-ref refs/heads/main "$BASE"

# ── what else is published ───────────────────────────────────────────────────
open p7 --no-base-gap --label "$word" "apps/b.txt=$TMP/new"
_assert_eq "label: scanned" "5 none" "$RC $(tip p7)"
mkdir -p "$W/private"
printf 'alpha plan\nbeta plan\n' >"$W/private/plan.txt"
git -C "$W" add private
git -C "$W" commit -qm private
BF="$W/private/plan.txt" open p7 --no-base-gap "apps/b.txt=$TMP/new"
_assert_eq "body: a private file is refused" "5 none" "$RC $(tip p7)"
_assert_contains "body: names it" "private/plan.txt" "$OUT"

# The repository is named to gh with its host.
slug() { (cd "$W" && bash -c 'source scripts/lib/plane-build.sh; _repo_config_field() { [[ "$1" == code_repo ]] && echo acme/public; }
  _pp_slug_of_config() { echo "$H"; }; _pb_slug'); }
_assert_eq "host: written out for github.com" "github.com/acme/public github.com/acme/public" "$(H= slug) $(H=github.com slug)"

# A lone copy of the script has no open.
mkdir -p "$TMP/lone" && cp "$W/scripts/lib/code-plane-pr.sh" "$TMP/lone/"
config '{"code_repo": "acme/public"}'
RC=0; OUT="$(cd "$W" && bash "$TMP/lone/code-plane-pr.sh" open --branch x 2>&1)" || RC=$?
_assert_eq "lone copy: open refuses" "5" "$RC"
_assert_contains "lone copy: says why" "open is for a project that mirrors" "$OUT"

# ── only where the project mirrors ───────────────────────────────────────────
config '{"code_repo": "acme/public"}'
open plain --no-base-gap "apps/b.txt=$TMP/new"
_assert_eq "off: open refuses" "5" "$RC"
RC=0; OUT="$(cd "$W" && bash scripts/lib/code-plane-pr.sh build --branch plain --message m --skip-guards test \
  --target-ref "$MERGED" --base-ref "$MERGED" --stack-on child "apps/b.txt=$TMP/new" 2>&1)" || RC=$?
_assert_eq "off: build --stack-on refuses" "5" "$RC"
_assert_eq "off: nothing was pushed" "none" "$(tip plain)"

echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
