#!/usr/bin/env bash
# tests/test_plane_scan.sh — scripts/lib/plane-scan.sh and the scanner's commit
# and text modes, in a throwaway repository with invented rules.
set -u

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

PASS=0
FAIL=0
_ok() { PASS=$((PASS + 1)); echo "PASS: $1"; }
_no() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; echo "      $2"; }
_assert_eq() { if [[ "$2" == "$3" ]]; then _ok "$1"; else _no "$1" "expected '$2', got '$3' :: $OUT"; fi; }
_assert_contains() { if [[ "$3" == *"$2"* ]]; then _ok "$1"; else _no "$1" "missing '$2' in: $3"; fi; }
_assert_not_contains() { if [[ "$3" != *"$2"* ]]; then _ok "$1"; else _no "$1" "'$2' in: $3"; fi; }

W="$TMP/w"
mkdir -p "$W/scripts/lib" "$W/open-source" "$W/.autonomous-team" "$W/notes"
cp "$SRC/scripts/check-forbidden-identifiers.sh" "$W/scripts/"
cp "$SRC"/scripts/lib/{plane-scan,plane-parity,project-root,repo-resolve,fx-paths,identity-resolve,identifier-rules-resolve}.sh "$W/scripts/lib/"
# Built from parts so this file itself holds no hit.
word="zebra""crossing"
cat >"$W/open-source/IDENTIFIER-RULES.txt" <<EOF
NO_IDENTITIES=declared
=== FORBIDDEN_PATTERNS_START ===
$word
=== FORBIDDEN_PATTERNS_END ===
EOF
ON='{"plane_mirror": true, "code_repo": "acme/public"}'
config() { printf '%s\n' "$1" >"$W/.autonomous-team/config.json"; }
config "$ON"
mkdir -p "$W/scripts/ci"
printf 'private/\tT\nsecret.md\tT\n' >"$W/scripts/ci/publish-denylist.local"
git -C "$W" init -q -b main
git -C "$W" add -A
git -C "$W" commit -qm base
BASE="$(git -C "$W" rev-parse HEAD)"
git -C "$W" update-ref refs/remotes/origin/main "$BASE"

# commit_with <path> <content> [message] — one commit on the base, its sha in SHA.
commit_with() {
  git -C "$W" reset -q --hard "$BASE"
  mkdir -p "$W/$(dirname "$1")"
  printf '%b' "$2" >"$W/$1"
  git -C "$W" add -f "$1"
  git -C "$W" commit -qm "${3:-change}"
  SHA="$(git -C "$W" rev-parse HEAD)"
}
scan() { RC=0; OUT="$(cd "$W" && bash scripts/lib/plane-scan.sh "$@" 2>&1)" || RC=$?; }

commit_with apps/a.txt 'fine\n'
scan commit "$SHA" "$BASE"
_assert_eq "commit: a clean one passes" "0" "$RC"

commit_with apps/a.txt "about $word\n"
scan commit "$SHA" "$BASE"
_assert_eq "commit: a forbidden line refuses" "5" "$RC"
_assert_contains "commit: names the file" "apps/a.txt" "$OUT"

commit_with .autonomous-team/x.md "$word\n"
scan commit "$SHA" "$BASE"
_assert_eq "commit: no path is excluded" "5" "$RC"

commit_with apps/a.txt "$word\n"
git -C "$W" reset -q --hard "$BASE"
printf 'clean\n' >"$W/apps-untracked.txt"
scan commit "$SHA" "$BASE"
_assert_eq "commit: read from git objects, not the working tree" "5" "$RC"
rm -f "$W/apps-untracked.txt"

commit_with apps/b.bin 'a\0b'
scan commit "$SHA" "$BASE"
_assert_eq "commit: a binary file refuses" "5" "$RC"

commit_with apps/a.txt '<<<<<<< mine\nx\n=======\n'
scan commit "$SHA" "$BASE"
_assert_eq "commit: conflict markers refuse" "5" "$RC"
_assert_not_contains "commit: the marked content is not printed" "mine" "$OUT"

commit_with apps/a.txt 'fine\n' "say $word"
scan commit "$SHA" "$BASE"
_assert_eq "commit: the message is scanned" "5" "$RC"

printf 'title %s\n' "$word" >"$TMP/title"
scan text "title=$TMP/title"
_assert_eq "text: a forbidden title refuses" "5" "$RC"
_assert_contains "text: names it by label and line" "title:1" "$OUT"
scan text "body=$TMP/absent"
_assert_eq "text: a missing file refuses" "5" "$RC"

commit_with apps/a.txt "$word\n"
scan push "$SHA"
_assert_eq "push: scans when the project mirrors" "5" "$RC"
config '{"code_repo": "acme/public"}'
scan push "$SHA"
_assert_eq "push: off only in the checkout, on at the default branch, refuses" "5" "$RC"
# Off on the default branch too: a commit there whose config.json lacks the switch.
OFF_BLOB="$(git -C "$W" hash-object -w "$W/.autonomous-team/config.json")"
GIT_INDEX_FILE="$TMP/idx-off" git -C "$W" read-tree "$BASE"
GIT_INDEX_FILE="$TMP/idx-off" git -C "$W" update-index --cacheinfo "100644,$OFF_BLOB,.autonomous-team/config.json"
OFF_TREE="$(GIT_INDEX_FILE="$TMP/idx-off" git -C "$W" write-tree)"
git -C "$W" update-ref refs/remotes/origin/main "$(git -C "$W" commit-tree "$OFF_TREE" -p "$BASE" -m off)"
scan push "$SHA"
_assert_eq "push: nothing when it does not" "0" "$RC"
_assert_eq "push: and says nothing" "" "$OUT"
git -C "$W" update-ref refs/remotes/origin/main "$BASE"

HOOKED="${ON%\}}, \"plane_mirror_scan_hook\": \"notes/scan.sh\"}"
commit_with apps/a.txt 'fine\n'
config "$HOOKED"
scan commit "$SHA" "$BASE"
_assert_eq "hook: configured but missing refuses" "5" "$RC"
printf 'printf "%%s\\n" "$*" >>"%s"; [[ -z "${GH_TOKEN:-}" ]]\n' "$TMP/hook.log" >"$W/notes/scan.sh"
GH_TOKEN="not-a-""token" scan commit "$SHA" "$BASE"
_assert_eq "hook: a passing one passes, without the token" "0" "$RC"
_assert_contains "hook: gets the commit and base" "--commit $SHA --base $BASE" "$(cat "$TMP/hook.log")"
_assert_contains "hook: and the message text" "--text commit-message=" "$(cat "$TMP/hook.log")"
printf 'echo "plan figure at a.txt:1"; exit 1\n' >"$W/notes/scan.sh"
scan commit "$SHA" "$BASE"
_assert_eq "hook: a refusing one refuses" "5" "$RC"
_assert_contains "hook: its words are shown" "plan figure" "$OUT"

# ── code-plane-pr.sh push and scan run it ────────────────────────────────────
cp "$SRC/scripts/lib/code-plane-pr.sh" "$W/scripts/lib/"
PUB="$TMP/acme/public.git"
git init -q --bare -b main "$PUB"
git -C "$W" push -q "$PUB" "$BASE:refs/heads/main"
git -C "$W" remote add code-plane "$PUB"
PUSH_ON='{"plane_mirror": true, "repo": "acme/plans", "code_repo": "acme/public", "plane_mirror_host": "local"}'
push() { RC=0; OUT="$(cd "$W" && bash scripts/lib/code-plane-pr.sh push --remote code-plane --branch work --commit "$1" --skip-guards test 2>&1)" || RC=$?; }
pushed() { git -C "$PUB" rev-parse -q --verify refs/heads/work || echo none; }

commit_with apps/a.txt "$word\n"
config "$PUSH_ON"
push "$SHA"
_assert_eq "code-plane-pr push: a forbidden line refuses" "5" "$RC"
_assert_eq "code-plane-pr push: nothing reaches the public repository" "none" "$(pushed)"
RC=0; OUT="$(cd "$W" && bash scripts/lib/code-plane-pr.sh scan "$SHA" "$BASE" 2>&1)" || RC=$?
_assert_eq "code-plane-pr scan: the same checks alone" "5" "$RC"

commit_with apps/a.txt 'fine\n'
config '{"plane_mirror": true, "code_repo": "acme/public"}'
push "$SHA"
_assert_eq "code-plane-pr push: a mirroring project pins the host" "1" "$RC"
config "$PUSH_ON"
push "$SHA"
_assert_eq "code-plane-pr push: a clean commit goes out" "0" "$RC"
_assert_eq "code-plane-pr push: to the public repository" "$SHA" "$(pushed)"

# ── the private list ─────────────────────────────────────────────────────────
for p in private/notes.md Secret.md; do
  commit_with "$p" 'nothing forbidden in here\n'
  config "$PUSH_ON"
  push "$SHA"
  _assert_eq "private path: $p is refused at push" "5" "$RC"
  _assert_contains "private path: $p is named" "private path, never published: $p" "$OUT"
done
commit_with apps/a.txt 'fine\n'
config "$PUSH_ON"
list="$W/scripts/ci/publish-denylist.local"
cp "$list" "$TMP/list"
: >"$list"
scan commit "$SHA" "$BASE"
_assert_eq "private path: an empty list refuses" "5" "$RC"
rm "$list"
scan commit "$SHA" "$BASE"
_assert_eq "private path: a missing list refuses" "5" "$RC"
cp "$TMP/list" "$list"

# ── a lone copy, as the header of code-plane-pr.sh allows ────────────────────
mkdir -p "$TMP/lone"
cp "$SRC/scripts/lib/code-plane-pr.sh" "$TMP/lone/"
git -C "$PUB" update-ref -d refs/heads/work
lone() { RC=0; OUT="$(cd "$W" && bash "$TMP/lone/code-plane-pr.sh" push --remote code-plane --branch work --commit "$1" --skip-guards test 2>&1)" || RC=$?; }
commit_with apps/a.txt 'fine\n'
config "$PUSH_ON"
lone "$SHA"
_assert_eq "lone copy: a mirroring project is refused" "1" "$RC"
_assert_eq "lone copy: and nothing is pushed" "none" "$(pushed)"
config '{"code_repo": "acme/public"}'
lone "$SHA"
_assert_eq "lone copy: pushes when mirroring is off" "0" "$RC"
_assert_eq "lone copy: the commit is there" "$SHA" "$(pushed)"

# ── warnings of the project's own scan ───────────────────────────────────────
commit_with apps/a.txt 'fine\n'
printf 'echo "WARNING: a word about money at a.txt:1"; echo "quiet line"\n' >"$W/notes/scan.sh"
config "$HOOKED"
scan commit "$SHA" "$BASE"
_assert_eq "warnings: a passing scan still passes" "0" "$RC"
_assert_contains "warnings: are shown" "WARNING: a word about money at a.txt:1" "$OUT"
_assert_not_contains "warnings: nothing else of its output is" "quiet line" "$OUT"

# ── a hook this checkout lost ────────────────────────────────────────────────
commit_with apps/a.txt 'fine\n'
config "${ON%\}}, \"plane_mirror_scan_hook\": 7}"
scan commit "$SHA" "$BASE"
_assert_eq "lost hook: a value that is not a string refuses" "5" "$RC"
_assert_contains "lost hook: says so" "is not a string" "$OUT"
# The default branch names one; built with plumbing, the checkout stays as it is.
config "$HOOKED"
blob="$(git -C "$W" hash-object -w .autonomous-team/config.json)"
NAMED="$(GIT_INDEX_FILE="$TMP/idx" git -C "$W" read-tree "$BASE" &&
  GIT_INDEX_FILE="$TMP/idx" git -C "$W" update-index --cacheinfo "100644,$blob,.autonomous-team/config.json" &&
  git -C "$W" commit-tree "$(GIT_INDEX_FILE="$TMP/idx" git -C "$W" write-tree)" -p "$BASE" -m named)"
git -C "$W" update-ref refs/remotes/origin/main "$NAMED"
config "$ON"
scan commit "$SHA" "$BASE"
_assert_eq "lost hook: named on the default branch only refuses" "5" "$RC"
_assert_contains "lost hook: says which side" "the default branch's config.json names a scan" "$OUT"
git -C "$W" update-ref -d refs/remotes/origin/main
scan commit "$SHA" "$BASE"
_assert_eq "lost hook: no default branch, one repository: as before" "0" "$RC"
config "$PUSH_ON"
scan commit "$SHA" "$BASE"
_assert_eq "lost hook: no default branch, two repositories: refuses" "5" "$RC"
_assert_contains "lost hook: says why" "cannot be read (fetch origin)" "$OUT"
git -C "$W" update-ref refs/remotes/origin/main "$BASE"
scan commit "$SHA" "$BASE"
_assert_eq "lost hook: none named anywhere stays as it is" "0" "$RC"

rm "$W/scripts/check-forbidden-identifiers.sh"
config "$ON"
scan commit "$SHA" "$BASE"
_assert_eq "scanner missing: refuses" "5" "$RC"

echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
