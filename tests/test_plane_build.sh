#!/usr/bin/env bash
# tests/test_plane_build.sh — what code-plane-pr.sh refuses in a project that
# mirrors before and after it builds a commit: a stale base, a rebuild that
# drops newer lines, paths and names that never go out; --delete and --merged;
# and the rules file's PATH_EXEMPT block. A throwaway repository, invented rules.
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
mkdir -p "$W/scripts/lib" "$W/scripts/ci" "$W/open-source" "$W/.autonomous-team" "$W/apps" "$W/docs"
cp "$SRC/scripts/check-forbidden-identifiers.sh" "$W/scripts/"
cp "$SRC"/scripts/lib/{code-plane-pr,plane-build,plane-scan,plane-parity,project-root,repo-resolve,fx-paths,identity-resolve,identifier-rules-resolve}.sh "$W/scripts/lib/"
rules() {
  {
    echo 'NO_IDENTITIES=declared'
    echo '=== FORBIDDEN_PATTERNS_START ==='
    echo "$word"
    echo '=== FORBIDDEN_PATTERNS_END ==='
    printf '%s' "${1:-}"
  } >"$W/open-source/IDENTIFIER-RULES.txt"
}
rules
config() { printf '%s\n' "$1" >"$W/.autonomous-team/config.json"; }
config "$ON"
printf 'private/\tT\n' >"$W/scripts/ci/publish-denylist.local"
printf 'one\ntwo\nthree\nfour\nfive\nsix\nseven\n' >"$W/apps/a.txt"
printf 'gone soon\n' >"$W/apps/old.txt"
printf 'kept\n' >"$W/docs/x.md"
git -C "$W" init -q -b main
git -C "$W" add apps docs
git -C "$W" commit -qm public
BASE="$(git -C "$W" rev-parse HEAD)"
git -C "$W" update-ref refs/remotes/origin/main "$BASE"  # a default branch to ask
PUB="$TMP/acme/public.git"
git init -q --bare -b main "$PUB"
git -C "$W" push -q "$PUB" "$BASE:refs/heads/main"
git -C "$W" remote add code-plane "$PUB"

# build [flags and PATH=FILE...] — RC, OUT (stderr) and SHA (stdout).
build() {
  RC=0
  SHA="$(cd "$W" && bash scripts/lib/code-plane-pr.sh build --branch "${B:-work}" --message change --skip-guards test \
    --target-ref "${TARGET:-$BASE}" --base-ref "${FROM:-${TARGET:-$BASE}}" "$@" 2>"$TMP/err")" || RC=$?
  OUT="$(cat "$TMP/err")"
}
file() { printf '%b' "$2" >"$TMP/$1"; printf '%s' "$TMP/$1"; }
has() { git -C "$W" cat-file -e "$SHA:$1" 2>/dev/null && echo yes || echo no; }

build "apps/a.txt=$(file a 'one\ntwo\nthree\nfour\nfive\nsix\nSEVEN\n')"
_assert_eq "setup: a build on the fresh tip passes" "0" "$RC"

# ── what never goes out, refused at build already ────────────────────────────
build "private/n.md=$(file n 'fine\n')"
_assert_eq "build: a private path is refused" "5" "$RC"
_assert_eq "build: and no commit is handed out" "" "$SHA"
build "apps/b.txt=$(file n "$word\n")"
_assert_eq "build: a forbidden line is refused" "5" "$RC"
build 'apps/a"b.txt'"=$(file n 'fine\n')"
_assert_eq "paths: a quote in a path is refused" "5" "$RC"
build "apps/a$(printf '\t')b.txt=$(file n 'fine\n')"
_assert_eq "paths: a control character in a path is refused" "5" "$RC"
head -c 8000001 /dev/zero | tr '\0' a >"$TMP/big"
build "apps/big.txt=$TMP/big"
_assert_eq "size: a file over 8 MB is refused" "5" "$RC"
_assert_contains "size: by its size, before the scans" "over 8000000 bytes" "$OUT"
for name in refs/heads/x x/main; do
  B="$name" build "apps/b.txt=$(file n 'fine\n')"
  _assert_eq "branch: $name is refused" "5" "$RC"
done

config '{"plane_mirror": true, "repo": "acme/public", "code_repo": "acme/public", "plane_mirror_host": "local"}'
build "apps/b.txt=$(file n 'fine\n')"
_assert_eq "same repo: code_repo equal to the private one refuses" "5" "$RC"
_assert_contains "same repo: says so" "must not be code_repo" "$OUT"
config "$ON"

# ── small things ─────────────────────────────────────────────────────────────
for url in 'https://evil.test?@github.com/acme/public' 'https://evil.test#@github.com/acme/public'; do
  OUT="$(cd "$W" && bash -c 'source scripts/lib/plane-parity.sh; _pp_url_host "$1"' _ "$url")"
  _assert_eq "host: of $url" "evil.test" "$OUT"
done
printf 'secret/\tT\nprivate/\tT\n' >"$W/scripts/ci/publish-denylist.local"
build "secret=$(file n 'fine\n')"
_assert_eq "list: a file named like a private folder is refused" "5" "$RC"
printf 'private/\tT\n' >"$W/scripts/ci/publish-denylist.local"
GIT_AUTHOR_NAME="$word" build "apps/b.txt=$(file n 'fine\n')"
_assert_eq "header: the author is scanned" "5" "$RC"
_assert_contains "header: under its name" "commit-header" "$OUT"
config '{"plane_mirror": true, "plane_mirror": false, "repo": "acme/plans", "code_repo": "acme/public", "plane_mirror_host": "local"}'
build "apps/b.txt=$(file n 'fine\n')"
_assert_eq "switch: named twice, once true, is refused" "5" "$RC"
_assert_contains "switch: says so" "more than once" "$OUT"
config "$ON"
# The public tree holds a file that is on the private list; deleting it says
# that the history keeps it.
printf 'private/\tT\ndocs/x.md\tT\n' >"$W/scripts/ci/publish-denylist.local"
build --delete docs/x.md
_assert_eq "delete: a file on the private list may be taken out" "0" "$RC"
_assert_contains "delete: says the history still holds it" "history still holds it" "$OUT"
printf 'private/\tT\n' >"$W/scripts/ci/publish-denylist.local"

# ── delete and merged ────────────────────────────────────────────────────────
build --delete apps/old.txt
_assert_eq "delete: builds" "0" "$RC"
_assert_eq "delete: the file is gone" "no" "$(has apps/old.txt)"
_assert_eq "delete: the others stay" "yes" "$(has apps/a.txt)"
build --delete apps/nothing.txt
_assert_eq "delete: a file that is not there is refused" "2" "$RC"

# The public main moves on: a.txt changes its first line, old.txt changes.
moved() {
  git -C "$W" read-tree "$BASE"
  local a o
  a="$(printf 'ONE from main\ntwo\nthree\nfour\nfive\nsix\nseven\n' | git -C "$W" hash-object -w --stdin)"
  o="$(printf 'changed\n' | git -C "$W" hash-object -w --stdin)"
  git -C "$W" update-index --add --cacheinfo "100644,$a,apps/a.txt" --cacheinfo "100644,$o,apps/old.txt"
  git -C "$W" commit-tree "$(git -C "$W" write-tree)" -p "$BASE" -m moved
}
# The branch is published as built on the old tip, then main moves.
build "apps/a.txt=$(file a 'one\ntwo\nthree\nfour\nfive\nsix\nSEVEN\n')"
git -C "$W" push -q "$PUB" "$SHA:refs/heads/work"
NEW="$(moved)"
git -C "$W" push -q "$PUB" "$NEW:refs/heads/main"

build "apps/b.txt=$(file n 'fine\n')"
_assert_eq "fresh: a target that is not the public tip is refused" "1" "$RC"
_assert_contains "fresh: says so" "not the current tip" "$OUT"
RC=0; OUT="$(cd "$W" && bash scripts/lib/code-plane-pr.sh scan "$SHA$NEW" "$BASE" 2>&1)" || RC=$?
_assert_eq "fresh: scan refuses a stale base too" "1" "$RC"

TARGET="$NEW" FROM="$BASE" build --delete apps/old.txt
_assert_eq "delete: a file the target changed is not deleted" "3" "$RC"

mine="$(file a 'one\ntwo\nthree\nfour\nfive\nsix\nSEVEN\n')"
TARGET="$NEW" FROM="$BASE" build "apps/a.txt=$mine"
_assert_eq "diverged: refused without --merged" "3" "$RC"
TARGET="$NEW" FROM="$BASE" build --merged apps/a.txt "apps/a.txt=$mine"
_assert_eq "merged: a file without the target's change is still refused" "3" "$RC"
both="$(file both 'ONE from main\ntwo\nthree\nfour\nfive\nsix\nSEVEN\n')"
TARGET="$NEW" FROM="$BASE" build --merged apps/a.txt "apps/a.txt=$both"
_assert_eq "merged: a file holding both changes builds" "0" "$RC"

TARGET="$NEW" build "apps/a.txt=$mine"
_assert_eq "stale: a rebuild that drops the base's new line is refused" "8" "$RC"
_assert_contains "stale: names the file" "stale rebuild: apps/a.txt is missing 1 of 1" "$OUT"
TARGET="$NEW" build "apps/a.txt=$both"
_assert_eq "stale: a rebuild that keeps it passes" "0" "$RC"
TARGET="$NEW" build --allow-revert apps/a.txt "apps/a.txt=$mine"
_assert_eq "stale: --allow-revert accepts it" "0" "$RC"
TARGET="$NEW" build --delete apps/old.txt
_assert_eq "stale: deleting a file the base changed is refused" "8" "$RC"
TARGET="$NEW" build --allow-revert docs/x.md "apps/a.txt=$both"
_assert_eq "stale: --allow-revert of a file not listed is an error" "2" "$RC"

# ── a rebuild against what the base really did ───────────────────────────────
ORIG='one\ntwo\nthree\nfour\nfive\nsix\nseven\n'
# published <branch> — public main back at BASE, the branch published with SEVEN.
published() {
  git -C "$PUB" update-ref refs/heads/main "$BASE"
  B="$1" build "apps/a.txt=$(file pub 'one\ntwo\nthree\nfour\nfive\nsix\nSEVEN\n')"
  git -C "$W" push -q "$PUB" "$SHA:refs/heads/$1"
}
# main_has <path> <content or -> — a commit on BASE that the public main becomes.
main_has() {
  git -C "$W" read-tree "$BASE"
  if [[ "$2" == - ]]; then
    git -C "$W" update-index --force-remove "$1"
  else
    git -C "$W" update-index --add --cacheinfo "100644,$(printf '%b' "$2" | git -C "$W" hash-object -w --stdin),$1"
  fi
  NEW="$(git -C "$W" commit-tree "$(git -C "$W" write-tree)" -p "$BASE" -m moved)"
  git -C "$W" push -q -f "$PUB" "$NEW:refs/heads/main"
}
rebuild() { B="$1" TARGET="$NEW" build "${@:2}"; }

published twice
main_has apps/a.txt 'one\nfive\nthree\nfour\nfive\nsix\nseven\n'
rebuild twice "apps/a.txt=$(file f 'one\ntwo\nthree\nfour\nfive\nsix\nSEVEN\n')"
_assert_eq "count: a changed line whose new text was there already is missed by no one" "8" "$RC"
_assert_contains "count: says so" "missing 1 of 1" "$OUT"
rebuild twice "apps/a.txt=$(file f 'one\nfive\nthree\nfour\nfive\nsix\nSEVEN\n')"
_assert_eq "count: the merged file passes" "0" "$RC"

published removed
main_has apps/a.txt 'one\ntwo\nfour\nfive\nsix\nseven\n'
stale="apps/a.txt=$(file f 'one\ntwo\nthree\nfour\nfive\nsix\nSEVEN\n')"
rebuild removed "$stale"
_assert_eq "removed: a line the base removed does not come back" "8" "$RC"
_assert_contains "removed: says so" "brings back 1 of 1" "$OUT"
rebuild removed --allow-revert apps/a.txt "$stale"
_assert_eq "removed: --allow-revert accepts it" "0" "$RC"
rebuild removed "apps/a.txt=$(file f 'one\ntwo\nfour\nfive\nsix\nSEVEN\n')"
_assert_eq "removed: the merged file passes" "0" "$RC"

published gone
main_has apps/a.txt -
rebuild gone "$stale"
_assert_eq "deleted: a file the base deleted does not come back" "8" "$RC"
_assert_contains "deleted: says so" "was deleted on the base" "$OUT"
rebuild gone --allow-revert apps/a.txt "$stale"
_assert_eq "deleted: --allow-revert accepts it" "0" "$RC"

published web
git -C "$W" read-tree "$SHA"
git -C "$W" update-index --add --cacheinfo "100644,$(printf 'from the web\n' | git -C "$W" hash-object -w --stdin),apps/a.txt"
FOREIGN="$(git -C "$W" commit-tree "$(git -C "$W" write-tree)" -p "$SHA" -m web)"
git -C "$W" push -q "$PUB" "$FOREIGN:refs/heads/web"
NEW="$BASE"
rebuild web "$stale"
_assert_eq "web: a second commit on the branch is no stale base" "0" "$RC"
_assert_contains "web: it is named" "holds 2 commits (newest ${FOREIGN:0:12})" "$OUT"
main_has docs/x.md 'moved\n'
rebuild web "$stale"
_assert_eq "web: nor after the base moved elsewhere" "0" "$RC"

git -C "$PUB" update-ref refs/heads/main "$BASE"
build --delete apps/
_assert_eq "delete: a folder is refused" "2" "$RC"
_assert_contains "delete: and called a folder" "is a folder" "$OUT"
build --delete apps/a.txt "apps/a.txt=$(file f "$ORIG")"
_assert_eq "delete: a path both listed and deleted is refused" "2" "$RC"
_assert_contains "delete: says so" "both listed and deleted" "$OUT"

mkdir -p "$TMP/lone"
cp "$W/scripts/lib/code-plane-pr.sh" "$TMP/lone/"
config '{"plane_mirror": true, "plane_mirror": false}'
RC=0; OUT="$(cd "$W" && bash "$TMP/lone/code-plane-pr.sh" scan HEAD HEAD 2>&1)" || RC=$?
_assert_eq "lone copy: the switch named twice, once true, refuses" "5" "$RC"
git -C "$PUB" update-ref refs/heads/main "$NEW"

# ── not mirroring: none of this ──────────────────────────────────────────────
config '{"code_repo": "acme/public"}'
build "apps/a.txt=$mine"
_assert_eq "off: an old target builds as before" "0" "$RC"

# ── PATH_EXEMPT ──────────────────────────────────────────────────────────────
rules "=== PATH_EXEMPT_START ===
$word	docs/	named there on purpose
=== PATH_EXEMPT_END ===
"
check() { RC=0; OUT="$(cd "$W" && bash scripts/check-forbidden-identifiers.sh "$@" 2>&1)" || RC=$?; }
git -C "$W" read-tree "$BASE"
git -C "$W" reset -q --hard "$BASE"
printf '%s\n' "$word" >>"$W/docs/x.md"
check --base "$BASE"
_assert_eq "exempt: the working tree scan passes an existing file under the prefix" "0" "$RC"
printf '%s\n' "$word" >"$W/docs/new.md"
check --base "$BASE"
_assert_eq "exempt: a new file there is still scanned" "1" "$RC"
rm "$W/docs/new.md"
printf '%s\n' "$word" >>"$W/apps/a.txt"
check --base "$BASE"
_assert_eq "exempt: outside the prefix it is still scanned" "1" "$RC"
git -C "$W" checkout -q -- apps/a.txt
git -C "$W" commit -qm exempt docs/x.md
check --commit HEAD --base "$BASE"
_assert_eq "exempt: --commit mode has no exemptions" "1" "$RC"
printf 'fine\n' >"$W/apps/q\"x.txt"
check --base HEAD
_assert_eq "names: an untracked file git quotes is refused, not skipped" "1" "$RC"
git -C "$W" add apps
check --base HEAD
_assert_eq "names: a staged one too" "1" "$RC"
git -C "$W" reset -q --hard HEAD
check --list-path-exemptions
_assert_eq "exempt: the list is printed" "$word	docs/" "$OUT"
rules "=== PATH_EXEMPT_START ===
no-such-pattern	docs/	stale
=== PATH_EXEMPT_END ===
"
check --base "$BASE"
_assert_eq "exempt: a stale entry fails" "1" "$RC"

# ── the switch missing from every checkout: the default branch is asked ──────
rules
default_config() { # <json> — commit it as the default branch's config.json
  local blob tree
  blob="$(printf '%s\n' "$1" | git -C "$W" hash-object -w --stdin)"
  GIT_INDEX_FILE="$TMP/idx-default" git -C "$W" read-tree "$BASE"
  GIT_INDEX_FILE="$TMP/idx-default" git -C "$W" update-index --add --cacheinfo "100644,$blob,.autonomous-team/config.json"
  tree="$(GIT_INDEX_FILE="$TMP/idx-default" git -C "$W" write-tree)"
  git -C "$W" update-ref refs/remotes/origin/main "$(git -C "$W" commit-tree "$tree" -p "$BASE" -m config)"
}
asked() { RC=0; OUT="$(cd "$W" && bash -c 'source scripts/lib/plane-parity.sh; pp_push_mirror' 2>&1)" || RC=$?; }
TWO='{"repo": "acme/plans", "code_repo": "acme/public"}'
config "$TWO"
default_config "$ON"
asked
_assert_eq "default branch: on there, missing here, refuses" "2" "$RC"
_assert_contains "default branch: says so" "the default branch's config.json has plane_mirror on" "$OUT"
build "apps/b.txt=$(file n 'fine\n')"
_assert_eq "default branch: and build refuses" "5" "$RC"
default_config "$TWO"
asked
_assert_eq "default branch: off there too, does not mirror" "1" "$RC"
git -C "$W" update-ref -d refs/remotes/origin/main
asked
_assert_eq "default branch: none, two repositories, refuses" "2" "$RC"
_assert_contains "default branch: says it cannot be read" "cannot be read" "$OUT"
config '{"repo": "acme/plans"}'
asked
_assert_eq "default branch: none, one repository, does not mirror" "1" "$RC"

echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
