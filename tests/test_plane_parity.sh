#!/usr/bin/env bash
# tests/test_plane_parity.sh — scripts/lib/plane-parity.sh.
#
# Builds real git repositories in a temp dir (a bare "private" repo, a bare
# "public" repo and a checkout wired to both as origin / code-plane) and runs a
# copy of the real script inside that checkout. No network, no gh.
#
#   overlay parser   comments, blanks, prefix vs exact, and every malformed
#                    shape failing closed
#   switch           on only with "plane_mirror": true and a code_repo
#   check            parity -> 0; extra product path on the private side -> 1
#                    and named; overlay-only difference -> 0; a missing remote,
#                    missing list or malformed list -> 2 (never "no overlay")
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/tests/helpers/assert.sh"
LIB="$REPO_ROOT/scripts/lib/plane-parity.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/plane-parity-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

# ── overlay parser ────────────────────────────────────────────────────────────
parse_rc() {
  local rc=0
  ( source "$LIB"; pp_overlay_parse <<<"$1" ) >/dev/null 2>&1 || rc=$?
  echo "$rc"
}

LIST=$'# private overlay\n\n.autonomous-team/\tops\nCLAUDE.md\tops\n  # indented comment\nscripts/ci/publish-denylist.local\tlist'
_assert_eq "parser: valid list accepted" "0" "$(parse_rc "$LIST")"
_assert_eq "parser: no tab" "1" "$(parse_rc $'CLAUDE.md ops')"
_assert_eq "parser: empty authority" "1" "$(parse_rc $'CLAUDE.md\t')"
_assert_eq "parser: third field" "1" "$(parse_rc $'CLAUDE.md\tops\textra')"
_assert_eq "parser: glob star" "1" "$(parse_rc $'apps/*\tops')"
_assert_eq "parser: glob question" "1" "$(parse_rc $'apps/?\tops')"
_assert_eq "parser: glob bracket" "1" "$(parse_rc $'apps/[a]\tops')"
_assert_eq "parser: absolute" "1" "$(parse_rc $'/etc/x\tops')"
_assert_eq "parser: dotdot" "1" "$(parse_rc $'a/../b\tops')"
_assert_eq "parser: leading dot-slash" "1" "$(parse_rc $'./a\tops')"
_assert_eq "parser: empty segment" "1" "$(parse_rc $'a//b\tops')"
_assert_eq "parser: only comments" "1" "$(parse_rc $'# nothing\n')"
_assert_eq "parser: one bad line poisons the list" "1" "$(parse_rc $'CLAUDE.md\tops\nbroken line')"

OUT="$( source "$LIB"; pp_overlay_parse <<<"$LIST"
  for p in .autonomous-team/x CLAUDE.md CLAUDE.md.bak xCLAUDE.md .autonomous-team apps/a.txt; do
    rc=0; pp_is_overlay "$p" || rc=$?
    printf '%s=%s\n' "$p" "$rc"
  done )"
_assert_contains "classify: prefix match" ".autonomous-team/x=0" "$OUT"
_assert_contains "classify: exact match" "CLAUDE.md=0" "$OUT"
_assert_contains "classify: exact is not a prefix" "CLAUDE.md.bak=1" "$OUT"
_assert_contains "classify: not a suffix match" "xCLAUDE.md=1" "$OUT"
_assert_contains "classify: prefix needs its slash" ".autonomous-team=1" "$OUT"
_assert_contains "classify: product path" "apps/a.txt=1" "$OUT"
NOLOAD="$( source "$LIB"; rc=0; pp_is_overlay x || rc=$?; echo "$rc" )"
_assert_eq "classify: an unloaded list is never 'not overlay'" "2" "$NOLOAD"

# ── fixture repositories ─────────────────────────────────────────────────────
OVERLAY_LIST=$'.autonomous-team/\tops\nCLAUDE.md\tops\nscripts/ci/publish-denylist.local\tlist\n'
ON='{"plane_mirror": true, "repo": "acme/plans", "code_repo": "acme/public", "plane_mirror_host": "local"}'

# new_world — fresh bare repos + a checkout "$W" (origin=private, code-plane=public).
new_world() {
  rm -rf "$TMP/w"; mkdir -p "$TMP/w"
  # The last two path parts are each repository's "owner/name".
  PRIV="$TMP/w/acme/plans.git"; PUB="$TMP/w/acme/public.git"; W="$TMP/w/tl"
  git init -q --bare -b main "$PRIV"; git init -q --bare -b main "$PUB"
  local s="$TMP/w/seed"; mkdir -p "$s"; git -C "$s" init -q -b main
  mkdir -p "$s/apps" "$s/docs"
  echo a > "$s/apps/a.txt"; echo c > "$s/docs/c.md"
  git -C "$s" add -A; git -C "$s" commit -q -m seed
  git -C "$s" push -q "$PUB" main
  # private = the same tree + overlay, unrelated history
  local f="$TMP/w/priv-src"; mkdir -p "$f"; git -C "$f" init -q -b main
  cp -R "$s/apps" "$s/docs" "$f/"
  mkdir -p "$f/.autonomous-team" "$f/scripts/ci"
  echo plan > "$f/.autonomous-team/plan.md"; echo claude > "$f/CLAUDE.md"
  printf '%s' "$OVERLAY_LIST" > "$f/scripts/ci/publish-denylist.local"
  git -C "$f" add -A; git -C "$f" commit -q -m "private main"
  git -C "$f" push -q "$PRIV" main
  git clone -q "$PRIV" "$W"
  git -C "$W" remote add code-plane "$PUB"
  git -C "$W" fetch -q code-plane
  # The script reads the config of the project it sits in.
  mkdir -p "$W/scripts/lib"
  cp "$REPO_ROOT"/scripts/lib/{plane-parity,repo-resolve,project-root,fx-paths}.sh "$W/scripts/lib/"
  config "$ON"
}
config() { printf '%s\n' "$1" > "$W/.autonomous-team/config.json"; }
public_commit() { # <path> <content>
  local c="$TMP/w/pubwork"; rm -rf "$c"; git clone -q "$PUB" "$c"
  mkdir -p "$c/$(dirname "$1")"; printf '%s\n' "$2" > "$c/$1"
  git -C "$c" add -A; git -C "$c" commit -q -m "change $1"; git -C "$c" push -q origin main
}
private_commit() { # <path> <content>
  local c="$TMP/w/privwork"; rm -rf "$c"; git clone -q "$PRIV" "$c"
  mkdir -p "$c/$(dirname "$1")"; printf '%s\n' "$2" > "$c/$1"
  git -C "$c" add -A; git -C "$c" commit -q -m "change $1"; git -C "$c" push -q origin main
}
fetch_all() { git -C "$W" fetch -q origin; git -C "$W" fetch -q code-plane; }
pp() { RC=0; OUT="$(cd "$W" && bash scripts/lib/plane-parity.sh "$@" 2>&1)" || RC=$?; }

# ── the switch ───────────────────────────────────────────────────────────────
new_world
for off in '{}' '{"code_repo": "acme/public"}' '{"plane_mirror": true}' \
    '{"plane_mirror": "true", "code_repo": "acme/public"}' '{"plane_mirror": false, "code_repo": "acme/public"}' 'not json'; do
  config "$off"
  pp check
  _assert_eq "switch: off for $off" "2" "$RC"
  _assert_contains "switch: says so for $off" "mirroring is off" "$OUT"
done

# ── check ────────────────────────────────────────────────────────────────────
new_world
pp check
_assert_eq "check: parity exits 0" "0" "$RC"
_assert_contains "check: says so" "planes in parity" "$OUT"

private_commit apps/extra.txt x; fetch_all
pp check
_assert_eq "check: extra product file on private exits 1" "1" "$RC"
_assert_contains "check: names the path" "apps/extra.txt" "$OUT"

new_world
private_commit .autonomous-team/more.md y
private_commit CLAUDE.md z; fetch_all
pp check
_assert_eq "check: overlay-only difference exits 0" "0" "$RC"

new_world
public_commit apps/new.txt n; fetch_all
pp check
_assert_eq "check: public ahead exits 1" "1" "$RC"
_assert_contains "check: names the public-only path" "apps/new.txt" "$OUT"

new_world
public_commit CLAUDE.md leak; fetch_all
pp check
_assert_eq "check: an overlay path on the public side exits 1" "1" "$RC"
_assert_contains "check: names the leaked path" "CLAUDE.md" "$OUT"

new_world
git -C "$W" remote remove code-plane
pp check
_assert_eq "check: missing remote exits 2" "2" "$RC"
_assert_contains "check: names the missing remote" "code-plane" "$OUT"

new_world
git -C "$W" remote set-url code-plane "$PRIV"
pp check
_assert_eq "check: one repository under two names exits 2" "2" "$RC"
_assert_contains "check: says same repository" "same repository" "$OUT"

new_world
c="$TMP/w/privwork"; git clone -q "$PRIV" "$c"
git -C "$c" rm -q scripts/ci/publish-denylist.local; git -C "$c" commit -q -m "no list"; git -C "$c" push -q origin main
fetch_all
pp check
_assert_eq "check: absent overlay list exits 2 (never 'no overlay')" "2" "$RC"
_assert_contains "check: names the list" "publish-denylist.local" "$OUT"

new_world
printf 'CLAUDE.md\tops\nbroken\n' > "$TMP/w/bad.list"
pp check --overlay-file "$TMP/w/bad.list"
_assert_eq "check: malformed list exits 2" "2" "$RC"
_assert_contains "check: says malformed" "malformed" "$OUT"
pp check --overlay-file "$TMP/w/does-not-exist"
_assert_eq "check: missing --overlay-file exits 2" "2" "$RC"

# ── sync ─────────────────────────────────────────────────────────────────────
priv_tip() { git -C "$PRIV" rev-parse main; }

new_world
head_before="$(git -C "$W" rev-parse HEAD)"
public_commit apps/new.txt n
c="$TMP/w/pubwork"; git -C "$c" rm -q docs/c.md; git -C "$c" commit -q -m rm; git -C "$c" push -q origin main
PP_SYNC_RESULT_FILE="$TMP/synced" pp sync
_assert_eq "sync: exits 0" "0" "$RC"
_assert_eq "sync: says from where to where it moved" "$head_before $(priv_tip)" "$(cat "$TMP/synced")"
_assert_contains "sync: reports the push" "pushed sync commit" "$OUT"
_assert_contains "sync: ends in parity" "planes in parity" "$OUT"
fetch_all
tip="$(priv_tip)"
_assert_eq "sync: first parent is old private main" "$head_before" "$(git -C "$W" rev-parse "$tip^1")"
_assert_eq "sync: second parent is public main" "$(git -C "$W" rev-parse code-plane/main)" "$(git -C "$W" rev-parse "$tip^2")"
files="$(git -C "$W" ls-tree -r --name-only "$tip")"
_assert_contains "sync: public addition arrives" "apps/new.txt" "$files"
_assert_not_contains "sync: public deletion arrives" "docs/c.md" "$files"
_assert_contains "sync: overlay stays" ".autonomous-team/plan.md" "$files"
_assert_eq "sync: checkout HEAD untouched" "$head_before" "$(git -C "$W" rev-parse HEAD)"
pp sync
_assert_contains "sync: a second run has nothing to do" "nothing to sync" "$OUT"

new_world
private_commit apps/a.txt local; public_commit apps/new.txt n
before="$(priv_tip)"
pp sync
_assert_eq "sync: drift exits 3" "3" "$RC"
_assert_contains "sync: drift names the path" "apps/a.txt" "$OUT"
_assert_eq "sync: drift changes nothing" "$before" "$(priv_tip)"

new_world
printf '#!/bin/sh\nexit 1\n' > "$PRIV/hooks/pre-receive"; chmod +x "$PRIV/hooks/pre-receive"
public_commit apps/new.txt n
pp sync
_assert_eq "sync: a push refused twice exits 4" "4" "$RC"

# ── the sync hook ────────────────────────────────────────────────────────────
HOOKED='{"plane_mirror": true, "repo": "acme/plans", "code_repo": "acme/public", "plane_mirror_host": "local", "plane_mirror_sync_hook": "hook.sh"}'
# hook_writing <path> — a hook that adds <path> to the tree it is given.
hook_writing() {
  cat > "$W/hook.sh" <<EOF
idx="\$(mktemp -u)"
GIT_INDEX_FILE="\$idx" git read-tree "\$1"
blob="\$(echo generated | git hash-object -w --stdin)"
GIT_INDEX_FILE="\$idx" git update-index --add --cacheinfo "100644,\$blob,$1"
GIT_INDEX_FILE="\$idx" git write-tree
rm -f "\$idx"
EOF
}
refused() { # <what>
  before="$(priv_tip)"
  pp sync
  _assert_eq "hook: $1 exits 5" "5" "$RC"
  _assert_eq "hook: $1 pushes nothing" "$before" "$(priv_tip)"
}

new_world; public_commit apps/new.txt n; config "$HOOKED"
refused "a missing hook"
echo 'exit 1' > "$W/hook.sh"; refused "a failing hook"
echo 'echo hello' > "$W/hook.sh"; refused "a hook that prints no tree"
hook_writing apps/sneak.txt; refused "a hook that changes a public path"
hook_writing .autonomous-team/generated.md
pp sync
_assert_eq "hook: an overlay change is synced" "0" "$RC"
_assert_contains "hook: the generated file arrives" ".autonomous-team/generated.md" "$(git -C "$PRIV" ls-tree -r --name-only main)"

# The hook gets no GitHub token, and only a script inside the project runs.
new_world; public_commit apps/new.txt n; config "$HOOKED"
echo 'echo "tokens=[${GH_TOKEN:-}${GITHUB_TOKEN:-}]" >&2; printf "%s\n" "$1"' > "$W/hook.sh"
GH_TOKEN=fake-"a" GITHUB_TOKEN=fake-"b" pp sync
_assert_contains "hook: sees neither token" "tokens=[]" "$OUT"
new_world; public_commit apps/new.txt n
printf 'echo "$1"\n' > "$TMP/w/outside.sh"
config "${HOOKED/hook.sh/../outside.sh}"
refused "a hook outside the project"

# ── where a push really goes ─────────────────────────────────────────────────
pub_tip() { git -C "$PUB" rev-parse main; }
leaks() { # <what> — sync must refuse before anything is written anywhere
  local priv_before pub_before
  priv_before="$(priv_tip)"; pub_before="$(pub_tip)"
  pp sync
  _assert_eq "push: $1 exits 2" "2" "$RC"
  _assert_eq "push: $1 leaves the public repository alone" "$pub_before" "$(pub_tip)"
  _assert_eq "push: $1 leaves the private repository alone" "$priv_before" "$(priv_tip)"
}

new_world; public_commit apps/new.txt n
git -C "$W" remote set-url --push origin "$PUB"
leaks "a public push address"
_assert_contains "push: names where it would go" "acme/public" "$OUT"

new_world; public_commit apps/new.txt n
git -C "$W" remote set-url --add --push origin "$PRIV"
git -C "$W" remote set-url --add --push origin "$PUB"
leaks "two push addresses"
_assert_contains "push: says there is not exactly one" "not exactly one push address" "$OUT"

new_world; public_commit apps/new.txt n
git -C "$W" config "url.$PUB.pushInsteadOf" "$PRIV"
leaks "pushInsteadOf"

# ── the remotes must be the configured repositories ──────────────────────────
new_world; public_commit apps/new.txt n
git clone -q --bare "$PUB" "$TMP/w/someone/fork.git"
git -C "$W" remote set-url code-plane "$TMP/w/someone/fork.git"
pp sync
_assert_eq "remotes: a fork as the public remote exits 2" "2" "$RC"
_assert_contains "remotes: names the configured code_repo" "acme/public" "$OUT"

new_world
config '{"plane_mirror": true, "repo": "acme/other", "code_repo": "acme/public", "plane_mirror_host": "local"}'
pp check
_assert_eq "remotes: a private remote that is not the configured one exits 2" "2" "$RC"

new_world
pp push-host code-plane
_assert_eq "push-host: a remote on the configured host passes" "0" "$RC"
git -C "$W" remote set-url --push code-plane "https://other.example/acme/public.git"
pp push-host code-plane
_assert_eq "push-host: a push address on another host is refused" "2" "$RC"
config '{"code_repo": "acme/public"}'
pp push-host code-plane
_assert_eq "push-host: nothing to check when mirroring is off" "0" "$RC"

new_world
config '{"plane_mirror": true, "code_repo": "acme/public", "plane_mirror_host": "local"}'
printf '%s\n' '{"repo": "acme/plans", "code_repo": "acme/public"}' > "$W/.autonomous-team/project.json"
pp check
_assert_eq "config: the private repository may be named in project.json only" "0" "$RC"

# ── the host, the token, the second look and no password prompts ─────────────
new_world
config "${ON/, \"plane_mirror_host\": \"local\"/}"
pp check
_assert_eq "host: without plane_mirror_host only github.com counts" "2" "$RC"
_assert_contains "host: names the configured host" "github.com" "$OUT"

# Built from parts: not a real token.
tok="not-a-"real-token
for where in "https://x:$tok@other.example/acme/plans.git" "https://$tok@other.example"; do
  new_world; public_commit apps/new.txt n
  git -C "$W" remote set-url --push origin "$where"
  leaks "a push address on another host"
  _assert_not_contains "push: the sentence holds no token" "$tok" "$OUT"
done

new_world; public_commit apps/new.txt n; config "$HOOKED"
printf 'git remote set-url --push origin %q\nprintf "%%s\\n" "$1"\n' "$PUB" > "$W/hook.sh"
before="$(priv_tip)"; pub_before="$(pub_tip)"
pp sync
_assert_eq "push: an address the hook changed is seen before the push" "2" "$RC"
_assert_eq "push: the public repository is untouched" "$pub_before" "$(pub_tip)"
_assert_eq "push: the private repository is untouched" "$before" "$(priv_tip)"

mkdir -p "$TMP/envgit"
cat > "$TMP/envgit/git" <<EOF
#!/usr/bin/env bash
case "\$1" in
  push|fetch) echo "\$1 prompt=\${GIT_TERMINAL_PROMPT:-unset} askpass=\${GIT_ASKPASS:-unset} ssh=\${SSH_ASKPASS:-none}" >> "$TMP/envgit.log" ;;
esac
exec "$(command -v git)" "\$@"
EOF
chmod +x "$TMP/envgit/git"
new_world; public_commit apps/new.txt n
PATH="$TMP/envgit:$PATH" GIT_TERMINAL_PROMPT=1 GIT_ASKPASS=/bin/false SSH_ASKPASS=/bin/false pp sync
_assert_eq "prompts: the sync still works" "0" "$RC"
_assert_contains "prompts: the push asks nothing" "push prompt=0 askpass=true ssh=none" "$(cat "$TMP/envgit.log")"
_assert_eq "prompts: nor does any fetch" "" "$(grep -v ' prompt=0 askpass=true ssh=none' "$TMP/envgit.log" || true)"

# A public file on the private list cannot be in private main at all.
new_world; public_commit CLAUDE.md theirs
before="$(priv_tip)"
pp sync
_assert_eq "clash: exits 2" "2" "$RC"
_assert_contains "clash: says why" "on the private (overlay) list" "$OUT"
_assert_contains "clash: names the path" $'\nCLAUDE.md' "$OUT"
_assert_eq "clash: nothing is pushed" "$before" "$(priv_tip)"

# ── renames across the overlay border ────────────────────────────────────────
# moved <bare repository> <from> <to>
moved() {
  local c="$TMP/w/movework"; rm -rf "$c"; git clone -q "$1" "$c"
  mkdir -p "$c/$(dirname "$3")"; git -C "$c" mv "$2" "$3"
  git -C "$c" commit -q -m "move $2"; git -C "$c" push -q origin main
}
for case in "apps/a.txt .autonomous-team/a.txt" ".autonomous-team/plan.md apps/plan.md"; do
  new_world; public_commit apps/new.txt n
  moved "$PRIV" ${case% *} ${case#* }
  before="$(priv_tip)"
  pp sync
  _assert_eq "rename on private ($case): drift, exit 3" "3" "$RC"
  _assert_eq "rename on private ($case): nothing pushed" "$before" "$(priv_tip)"
done
new_world; moved "$PUB" apps/a.txt .autonomous-team/a.txt
before="$(priv_tip)"
pp sync
_assert_eq "rename: public file to a private path is refused" "2" "$RC"
_assert_contains "rename: names it" ".autonomous-team/a.txt" "$OUT"
_assert_eq "rename: nothing pushed" "$before" "$(priv_tip)"

# ── a fetch that fails ───────────────────────────────────────────────────────
new_world; public_commit apps/new.txt n
mv "$PUB" "$PUB.away"
before="$(priv_tip)"
pp sync
_assert_eq "fetch: a failed fetch exits 2" "2" "$RC"
_assert_contains "fetch: says so" "fetch of code-plane failed" "$OUT"
_assert_eq "fetch: nothing pushed" "$before" "$(priv_tip)"

# ── a sync ended in the middle, then run again ───────────────────────────────
# A stand-in git that kills the script at its push: before it, or right after.
mkdir -p "$TMP/killer"
cat > "$TMP/killer/git" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == push ]]; then
  [[ "\$KILL_AT" == after ]] && "$(command -v git)" "\$@"
  script=\$PPID  # the script, or the "timeout" it runs a push under
  [[ "\$(ps -o comm= -p \$script)" == timeout ]] && script=\$(ps -o ppid= -p \$script)
  kill -KILL \$script
  exit 1
fi
exec "$(command -v git)" "\$@"
EOF
chmod +x "$TMP/killer/git"
for at in before after; do
  new_world; public_commit apps/new.txt n
  before="$(priv_tip)"
  PATH="$TMP/killer:$PATH" KILL_AT=$at pp sync
  _assert_eq "ended $at the push: the script died" "137" "$RC"
  pp sync
  _assert_eq "ended $at the push: the next run exits 0" "0" "$RC"
  _assert_contains "ended $at the push: in parity" "planes in parity" "$OUT"
  _assert_eq "ended $at the push: one sync commit, nothing doubled" "1" \
    "$(git -C "$PRIV" rev-list --first-parent --count "$before..main")"
done

summary
