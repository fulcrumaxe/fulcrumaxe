#!/usr/bin/env bash
# tests/test_plane_scan_hardening.sh — ways around the checks of what goes to
# the public repository: personal git settings, broken bytes, another engine
# copy, other config files, names, copied private files, the project's own scan.
# A throwaway repository with invented rules.
set -u

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
unset AUTONOMOUS_TEAM_CONFIG CPP_NET_TIMEOUT PLANE_SCAN_HOOK_TIMEOUT

PASS=0
FAIL=0
OUT=""
_ok() { PASS=$((PASS + 1)); echo "PASS: $1"; }
_no() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; echo "      $2"; }
_assert_eq() { if [[ "$2" == "$3" ]]; then _ok "$1"; else _no "$1" "expected '$2', got '$3' :: $OUT"; fi; }
_assert_contains() { if [[ "$3" == *"$2"* ]]; then _ok "$1"; else _no "$1" "missing '$2' in: $3"; fi; }

# Built from parts so this file itself holds no hit.
word="zebra""crossing"
ON='{"plane_mirror": true, "repo": "acme/plans", "code_repo": "acme/public", "plane_mirror_host": "local"}'
HOOKED="${ON%\}}, \"plane_mirror_scan_hook\": \"notes/scan.sh\"}"

# engine_into <dir> — the scripts under test.
engine_into() {
  mkdir -p "$1/scripts/lib"
  cp "$SRC/scripts/check-forbidden-identifiers.sh" "$1/scripts/"
  cp "$SRC"/scripts/lib/{code-plane-pr,plane-scan,plane-parity,project-root,repo-resolve,fx-paths,identity-resolve,identifier-rules-resolve}.sh "$1/scripts/lib/"
}
rules_into() {
  mkdir -p "$1/open-source"
  cat >"$1/open-source/IDENTIFIER-RULES.txt" <<EOF
NO_IDENTITIES=declared
=== FORBIDDEN_PATTERNS_START ===
$word
=== FORBIDDEN_PATTERNS_END ===
EOF
}

W="$TMP/w"
engine_into "$W"
rules_into "$W"
mkdir -p "$W/.autonomous-team" "$W/notes" "$W/scripts/ci" "$W/private" "$W/apps"
config() { printf '%s\n' "$1" >"$W/.autonomous-team/config.json"; }
config "$ON"
printf 'keep\n' >"$W/apps/keep.txt"
git -C "$W" init -q -b main
git -C "$W" add apps
git -C "$W" commit -qm public
BASE="$(git -C "$W" rev-parse HEAD)"
git -C "$W" update-ref refs/remotes/origin/main "$BASE"  # a default branch to ask
PUB="$TMP/acme/public.git"
git init -q --bare -b main "$PUB"
git -C "$W" push -q "$PUB" "$BASE:refs/heads/main"
git -C "$W" remote add code-plane "$PUB"
# The checkout itself is private: it holds more than the public repository.
printf 'private/\tT\n' >"$W/scripts/ci/publish-denylist.local"
printf 'the private plan of the house\n' >"$W/private/plan.txt"
printf 'echo ok\n' >"$W/notes/scan.sh"
git -C "$W" add private scripts/ci notes
git -C "$W" commit -qm private

# commit_with <path> <content> [message] [<parent>] — one commit on the public
# base, built as code-plane-pr.sh builds it, without touching the checkout.
# Its sha in SHA.
commit_with() {
  local parent="${4:-$BASE}" blob tree
  rm -f "$TMP/index"
  blob="$(printf '%b' "$2" | git -C "$W" hash-object -w --stdin)"
  GIT_INDEX_FILE="$TMP/index" git -C "$W" read-tree "$parent"
  GIT_INDEX_FILE="$TMP/index" git -C "$W" update-index --add --cacheinfo "100644,$blob,$1"
  tree="$(GIT_INDEX_FILE="$TMP/index" git -C "$W" write-tree)"
  SHA="$(git -C "$W" commit-tree "$tree" -p "$parent" -m "${3:-change}")"
}
scan() { RC=0; OUT="$(cd "$W" && bash scripts/lib/plane-scan.sh "$@" 2>&1)" || RC=$?; }
pushed() { git -C "$PUB" rev-parse -q --verify "refs/heads/${1:-work}" || echo none; }
push() { RC=0; OUT="$(cd "$W" && bash "${TOOL:-scripts/lib/code-plane-pr.sh}" push --remote code-plane --branch "${2:-work}" --commit "$1" --skip-guards test 2>&1)" || RC=$?; }
unpush() { git -C "$PUB" update-ref -d refs/heads/work; }
# refused <name> — the last scan or push said no and nothing went out.
refused() {
  if [[ "$RC" -ne 0 && "$(pushed)" == none ]]; then _ok "$1"; else _no "$1" "rc=$RC pushed=$(pushed) :: $OUT"; fi
}

commit_with apps/a.txt 'fine\n'
push "$SHA"
_assert_eq "setup: a clean commit goes out" "0" "$RC"
unpush

# ── personal git settings ────────────────────────────────────────────────────
for setting in diff.noprefix=true diff.dstPrefix=elsewhere/ diff.mnemonicPrefix=true; do
  commit_with apps/a.txt "about $word\n"
  git -C "$W" config "${setting%%=*}" "${setting#*=}"
  push "$SHA"
  refused "settings: $setting does not hide a line"
  git -C "$W" config --unset "${setting%%=*}"
done

commit_with apps/a.txt "about $word\n"
git -C "$W" config diff.hide.textconv "sed s/$word/nothing/"
printf '*.txt diff=hide\n' >"$W/.git/info/attributes"
push "$SHA"
refused "settings: a textconv does not rewrite what is scanned"
git -C "$W" config --unset diff.hide.textconv
rm "$W/.git/info/attributes"

commit_with private/new.md 'nothing forbidden\n'
git -C "$W" config diff.relative true
mkdir -p "$W/apps"
RC=0; OUT="$(cd "$W/apps" && bash ../scripts/lib/plane-scan.sh commit "$SHA" "$BASE" 2>&1)" || RC=$?
_assert_eq "settings: diff.relative in a subfolder keeps the private path in view" "5" "$RC"
_assert_contains "settings: and names it" "private/new.md" "$OUT"
git -C "$W" config --unset diff.relative

# ── bytes the line scan could not read ───────────────────────────────────────
commit_with apps/a.txt "caf\\xff $word\n"
LC_ALL=C.UTF-8 push "$SHA"
refused "bytes: a broken UTF-8 byte does not drop a hit"

long="$(printf 'a%.0s' {1..9000})"
commit_with apps/late.txt "$long\\n\\0z\\0e\n"
push "$SHA"
refused "bytes: a NUL byte after the first 8000 is refused"
_assert_contains "bytes: and says why" "NUL byte" "$OUT"

# ── another engine copy ──────────────────────────────────────────────────────
OTHER="$TMP/other"
engine_into "$OTHER"
rules_into "$OTHER"
git -C "$OTHER" init -q -b main
commit_with apps/a.txt "about $word\n"
TOOL="$OTHER/scripts/lib/code-plane-pr.sh" push "$SHA"
refused "another copy: pushing this project with it is refused"
_assert_contains "another copy: says which project it belongs to" "belongs to" "$OUT"
config '{"code_repo": "acme/public"}'
commit_with apps/a.txt 'fine\n'
config '{"code_repo": "acme/public"}'
TOOL="$OTHER/scripts/lib/code-plane-pr.sh" push "$SHA"
_assert_eq "another copy: as before when neither mirrors" "0" "$RC"
unpush
config "$ON"

# ── other config files ───────────────────────────────────────────────────────
commit_with apps/a.txt "$word\n"
config '{"plane_mirror": "yes", "code_repo": "acme/public", "plane_mirror_host": "local"}'
push "$SHA"
refused "config: plane_mirror that is neither true nor false refuses"
config "$ON"
printf '{"plane_mirror": false, "code_repo": "acme/public"}\n' >"$TMP/off.json"
AUTONOMOUS_TEAM_CONFIG="$TMP/off.json" push "$SHA"
refused "config: AUTONOMOUS_TEAM_CONFIG cannot switch the checks off"

# ── names ────────────────────────────────────────────────────────────────────
commit_with "apps/$word.txt" 'fine\n'
push "$SHA"
refused "names: a file name is scanned"
commit_with apps/a.txt 'fine\n'
push "$SHA" "$word"
_assert_eq "names: a branch name is scanned" "none" "$(pushed "$word")"
GIT_AUTHOR_NAME="$word" commit_with apps/a.txt 'fine\n'
push "$SHA"
refused "names: the author is scanned"
GIT_COMMITTER_EMAIL="$word@example.test" commit_with apps/a.txt 'fine\n'
push "$SHA"
refused "names: the committer's address is scanned"

# ── private files ────────────────────────────────────────────────────────────
commit_with apps/copy.txt 'the private plan of the house\n'
push "$SHA"
refused "private: a copy of a private file under another name is refused"
commit_with scripts/ci/publish-denylist.local 'other/\tT\n'
push "$SHA"
refused "private: the list itself is private without naming itself"
# A leaked file that is already public can be taken out.
commit_with private/leak.txt 'already out\n'
leaked="$SHA"
rm -f "$TMP/index"
GIT_INDEX_FILE="$TMP/index" git -C "$W" read-tree "$BASE"
tree="$(GIT_INDEX_FILE="$TMP/index" git -C "$W" write-tree)"
SHA="$(git -C "$W" commit-tree "$tree" -p "$leaked" -m 'take it out')"
scan commit "$SHA" "$leaked"
_assert_eq "private: deleting a file on a private path is allowed" "0" "$RC"

# ── the project's own scan ───────────────────────────────────────────────────
commit_with apps/a.txt 'fine\n'
printf 'sleep 30\n' >"$W/notes/scan.sh"
config "$HOOKED"
started=$SECONDS
PLANE_SCAN_HOOK_TIMEOUT=1 scan commit "$SHA" "$BASE"
_assert_eq "own scan: it has a time limit" "5" "$RC"
if ((SECONDS - started < 20)); then _ok "own scan: the limit is kept"; else _no "own scan: the limit is kept" "took $((SECONDS - started)) s"; fi

commit_with apps/a.txt 'fine\n'
printf 'git remote set-url code-plane %q\n' "$TMP/elsewhere/repo.git" >"$W/notes/scan.sh"
config "$HOOKED"
push "$SHA"
refused "own scan: a remote changed by it is seen before the push"
git -C "$W" remote set-url code-plane "$PUB"

commit_with notes/scan.sh 'true\n'
config "$HOOKED"
scan commit "$SHA" "$BASE"
_assert_eq "own scan: a commit that changes it is refused" "5" "$RC"
_assert_contains "own scan: says so" "changes the project's own scan" "$OUT"

# ── a push the time limit cuts off ───────────────────────────────────────────
commit_with apps/a.txt 'fine\n'
config "$ON"
printf '#!/bin/sh\nsleep 20\nexit 1\n' >"$PUB/hooks/pre-receive"
chmod +x "$PUB/hooks/pre-receive"
CPP_NET_TIMEOUT=2 push "$SHA"
_assert_contains "slow push: says how long it waited" "took longer than 2 seconds" "$OUT"
_assert_contains "slow push: says nothing changed" "nothing was changed" "$OUT"
_assert_contains "slow push: names the setting" "CPP_NET_TIMEOUT" "$OUT"
if [[ "$OUT" != *"the push was rejected"* ]]; then _ok "slow push: is not called rejected"; else _no "slow push: is not called rejected" "$OUT"; fi
rm "$PUB/hooks/pre-receive"

# ── installed layout: the rules are the project's ────────────────────────────
P="$TMP/installed"
engine_into "$P/.fulcrumaxe/engine"
rules_into "$P"
mkdir -p "$P/.autonomous-team" "$P/scripts/ci" "$P/apps"
printf '%s\n' "$ON" >"$P/.autonomous-team/config.json"
printf 'private/\tT\n' >"$P/scripts/ci/publish-denylist.local"
git -C "$P" init -q -b main
git -C "$P" add -A
git -C "$P" commit -qm base
pbase="$(git -C "$P" rev-parse HEAD)"
git -C "$P" update-ref refs/remotes/origin/main "$pbase"  # a default branch to ask
layout() {
  printf '%s\n' "$1" >"$P/apps/a.txt"
  git -C "$P" add apps/a.txt
  git -C "$P" commit -qm change
  RC=0; OUT="$(cd "$P" && bash .fulcrumaxe/engine/scripts/lib/plane-scan.sh commit HEAD "$pbase" 2>&1)" || RC=$?
}
layout fine
_assert_eq "installed: a clean commit passes with the project's rules" "0" "$RC"
layout "about $word"
_assert_eq "installed: and the project's rules refuse" "5" "$RC"
_assert_contains "installed: for the line, not for missing rules" "apps/a.txt" "$OUT"
RC=0; OUT="$(cd "$P" && bash .fulcrumaxe/engine/scripts/check-forbidden-identifiers.sh --commit HEAD --base "$pbase" 2>&1)" || RC=$?
_assert_contains "summary: base and patterns are apart" " patterns=" "$OUT"

# ── the host of a remote ─────────────────────────────────────────────────────
# shellcheck source=scripts/lib/plane-parity.sh
source "$SRC/scripts/lib/plane-parity.sh"
_assert_eq "host: an @ in the path of a URL" "evil.example" "$(_pp_url_host 'https://evil.example/x@github.com/acme/public')"
_assert_eq "host: an @ in an scp path" "evil.example" "$(_pp_url_host 'evil.example:x@github.com/acme/public')"
_assert_eq "host: a user before an scp host" "github.com" "$(_pp_url_host 'git@github.com:acme/public.git')"

echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
