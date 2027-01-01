#!/usr/bin/env bash
# tests/test_plane_merge_guards.sh — what scripts/merge-and-hook.sh refuses in a
# project with "plane_mirror": true (scripts/lib/plane-merge-guards.sh), and
# that it does nothing of it otherwise.
#
# Runs the REAL scripts/merge-and-hook.sh (which sets `set -euo pipefail`
# itself) from a throwaway copy of the scripts, python and config trees, with a
# stub `gh` first on PATH that answers from files. Every case stops at a
# refusal, so nothing is ever merged and no network call is made. The proof
# that a case got PAST a guard is that it dies on the next gate (the
# merge-gate label check), whose message is asserted.
#
# Cases:
#   off        no plane_mirror, with or without code_repo: nothing is added
#   default    pr_plane_default=code: resolves to code without touching the
#              private repo; --plane discussion still pins the private one
#   author     trusted author passes; outside author refused by name; unreadable
#              author and a failed trust-set lookup refuse
#   overlay    private PR: overlay-only passes; any other path (incl. a
#              rename's old path) is refused and named; missing or malformed
#              overlay list refuses
#   half       mirroring half configured, or an unreadable config.json,
#              refuses before any gh call
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/tests/helpers/assert.sh"
command -v jq >/dev/null || { echo "test_plane_merge_guards: jq is required (the stub gh runs the script's --jq expression)" >&2; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/plane-merge-guards-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

ROOT="$TMP/root"
STUB="$TMP/stubbin"
FAKE="$TMP/fake"
mkdir -p "$ROOT/scripts/ci" "$ROOT/.autonomous-team" "$STUB" "$FAKE"
cp -R "$REPO_ROOT/scripts/lib" "$ROOT/scripts/lib"
cp "$REPO_ROOT/scripts/merge-and-hook.sh" "$ROOT/scripts/merge-and-hook.sh"
cp -R "$REPO_ROOT/fx_engine" "$ROOT/fx_engine"
find "$ROOT" -name __pycache__ -type d -prune -exec rm -rf {} + 2>/dev/null || true
git -C "$ROOT" init -q  # its own checkout, wherever TMPDIR is: the trusted root

cat > "$STUB/gh" <<'EOF'
#!/usr/bin/env bash
# Stub gh. Data files under $FAKE:
#   exists.<owner>_<repo>.<pr>   PR exists on that repo
#   author.<owner>_<repo>.<pr>   login printed for `pr view --json author`
#   files.<owner>_<repo>.<pr>    JSON array of {filename, previous_filename?}
#                                for pulls/<pr>/files; the --jq expression the
#                                script passes is run on it by real jq
#   collab.json                  collaborators payload (absent => lookup fails)
echo "$*" >> "$FAKE/calls.log"
key() { echo "${1//\//_}"; }
if [ "$1" = "api" ]; then
  p="$2"
  if [[ "$p" =~ ^repos/([^/]+/[^/]+)/pulls/([0-9]+)/files$ ]]; then
    f="$FAKE/files.$(key "${BASH_REMATCH[1]}").${BASH_REMATCH[2]}"
    [ -f "$f" ] || exit 1
    expr=""; prev=""
    for a in "$@"; do [ "$prev" = "--jq" ] && expr="$a"; prev="$a"; done
    if [ -n "$expr" ]; then jq -r "$expr" "$f"; else cat "$f"; fi
    exit 0
  fi
  if [[ "$p" =~ ^repos/([^/]+/[^/]+)/pulls/([0-9]+)$ ]]; then
    [ -f "$FAKE/exists.$(key "${BASH_REMATCH[1]}").${BASH_REMATCH[2]}" ] || exit 1
    case "$*" in *head.sha*) echo "deadbeef" ;; *) echo "${BASH_REMATCH[2]}" ;; esac
    exit 0
  fi
  if [[ "$p" =~ ^repos/[^/]+/[^/]+/collaborators ]]; then
    [ -f "$FAKE/collab.json" ] || exit 1
    cat "$FAKE/collab.json"; exit 0
  fi
  exit 1
fi
if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
  pr="$3"; repo=""; prev=""
  for a in "$@"; do [ "$prev" = "--repo" ] && repo="$a"; prev="$a"; done
  case "$*" in
    *"--json author"*)
      f="$FAKE/author.$(key "$repo").$pr"
      [ -f "$f" ] || exit 1
      cat "$f"; exit 0 ;;
    *"--json labels"*) exit 0 ;;
    # The fx/ branch refusal reads the head branch: an ordinary name by default.
    *"--json headRefName"*) echo "${STUB_HEAD_REF:-test-branch}"; exit 0 ;;
    *"--json headRefOid"*) echo "deadbeef"; exit 0 ;;
  esac
fi
exit 1
EOF
chmod +x "$STUB/gh"

PRIV="acme/priv"
PUB="acme/pub"
PR=7

# new_case <name> <config-extra-json-fragment>  — fresh config, state, fake data
new_case() {
  rm -rf "$FAKE" "$TMP/state" "$TMP/logs"
  mkdir -p "$FAKE" "$TMP/state" "$TMP/logs"
  printf '# overlay\n.autonomous-team/\tops\nCLAUDE.md\tops\n' > "$ROOT/scripts/ci/publish-denylist.local"
  # A project with a second repository says plane_mirror too, unless MIRROR=0.
  local mirror=""
  if [[ "$2" == *code_repo* && "${MIRROR:-1}" != 0 ]]; then mirror=',"plane_mirror":true'; fi
  printf '{"repo":"%s","bot_account":"bot-acct","boss_github_username":"boss-user"%s%s}\n' \
    "$PRIV" "$2" "$mirror" > "$ROOT/.autonomous-team/config.json"
  # A complete flip also carries code_repo in project.json (the file Python
  # reads); a case that sets code_repo in config.json only is the half flip.
  local proj_extra=""
  if [[ "$2" == *code_repo* && "${PROJECT_HALF_FLIP:-0}" != 1 ]]; then proj_extra=",\"code_repo\":\"$PUB\""; fi
  printf '{"repo":"%s"%s}\n' "$PRIV" "$proj_extra" > "$ROOT/.autonomous-team/project.json"
  default_branch '{}'
}
# default_branch <json> — what config.json says on the default branch
default_branch() {
  local blob sub tree commit
  blob="$(printf '%s\n' "$1" | git -C "$ROOT" hash-object -w --stdin)"
  sub="$(printf '100644 blob %s\tconfig.json\n' "$blob" | git -C "$ROOT" mktree)"
  tree="$(printf '040000 tree %s\t.autonomous-team\n' "$sub" | git -C "$ROOT" mktree)"
  commit="$(GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    git -C "$ROOT" commit-tree "$tree" -m config)"
  git -C "$ROOT" update-ref refs/remotes/origin/main "$commit"
}
no_default_branch() { git -C "$ROOT" update-ref -d refs/remotes/origin/main; }
# guards <plane> — pm_merge_guards itself, without the config check before it
guards() {
  RC=0
  OUT="$(env -u AUTONOMOUS_TEAM_REPO PATH="$STUB:$PATH" FAKE="$FAKE" bash -c '
    source "$1/scripts/lib/plane-merge-guards.sh" && pm_merge_guards "$1" "$2" "$3" "$4"' \
    _ "$ROOT" "$PR" "$([[ "$1" == code ]] && echo "$PUB" || echo "$PRIV")" "$1" 2>&1)" || RC=$?
}
DIVERGED=",\"code_repo\":\"$PUB\",\"discussion_repo\":\"$PRIV\""

# run_mah <args...> — sets OUT (stdout+stderr) and RC
run_mah() {
  RC=0
  OUT="$(env -u AUTONOMOUS_TEAM_REPO -u VERCEL_PLUGIN_BOOTSTRAP_HINTS \
      PATH="$STUB:$PATH" FAKE="$FAKE" \
      AUTONOMOUS_TEAM_STATE_DIR="$TMP/state" MERGE_AND_HOOK_LOG_DIR="$TMP/logs" \
      bash "$ROOT/scripts/merge-and-hook.sh" "$@" 2>&1)" || RC=$?
}
calls() { cat "$FAKE/calls.log" 2>/dev/null || true; }
exists_on() { : > "$FAKE/exists.${1//\//_}.$PR"; }
author_of() { printf '%s\n' "$2" > "$FAKE/author.${1//\//_}.$PR"; }
files_of() { local repo="$1"; shift; printf '%s\n' "$@" | jq -R '{filename: .}' | jq -s . > "$FAKE/files.${repo//\//_}.$PR"; }
# rename_files_of <repo> <new> <old> [<new> <old> ...] — renames (previous_filename set)
rename_files_of() {
  local repo="$1"; shift
  local -a objs=()
  while [ "$#" -gt 0 ]; do objs+=("$(jq -n --arg n "$1" --arg o "$2" '{filename: $n, previous_filename: $o}')"); shift 2; done
  printf '%s\n' "${objs[@]}" | jq -s . > "$FAKE/files.${repo//\//_}.$PR"
}
collab() { printf '[{"login":"%s","permissions":{"push":true}}]\n' "$1" > "$FAKE/collab.json"; }
NEXT_GATE="does not carry the required"

# ── unset: nothing changes, no extra API call ────────────────────────────────
new_case unset ""
exists_on "$PRIV"
run_mah --pr "$PR"
_assert_eq "unset: reaches the label gate" "1" "$RC"
_assert_contains "unset: passes the plane resolver and hits the next gate" "$NEXT_GATE" "$OUT"
_assert_not_contains "unset: no author lookup" "collaborators" "$(calls)"
_assert_not_contains "unset: no changed-files lookup" "/files" "$(calls)"
_assert_not_contains "unset: no guard message" "trust set" "$OUT"

# ── ambiguous: diverged planes, no default, PR on both ──────────────────────
new_case ambiguous "$DIVERGED"
exists_on "$PRIV"; exists_on "$PUB"
run_mah --pr "$PR"
_assert_eq "ambiguous: refused" "1" "$RC"
_assert_contains "ambiguous: names the problem" "BOTH planes" "$OUT"

# ── default: pr_plane_default=code ───────────────────────────────────────────
new_case default "$DIVERGED,\"pr_plane_default\":\"code\""
exists_on "$PRIV"; exists_on "$PUB"
author_of "$PUB" "bot-acct"; collab alice
run_mah --pr "$PR"
_assert_contains "default: resolves to code and passes the author guard" "is in the trust set" "$OUT"
_assert_contains "default: continues to the next gate" "$NEXT_GATE" "$OUT"
_assert_not_contains "default: private repo is never probed" "repos/$PRIV/pulls" "$(calls)"

# --plane discussion still pins the private plane
files_of "$PRIV" "CLAUDE.md" ".autonomous-team/x.json"
run_mah --pr "$PR" --plane discussion
_assert_contains "pin: --plane discussion reaches the overlay guard" "touches only overlay paths" "$OUT"
_assert_contains "pin: and then the next gate" "$NEXT_GATE" "$OUT"
_assert_contains "pin: the private repo was asked" "repos/$PRIV/pulls/$PR" "$(calls)"

# ── bogus value is refused, not ignored ──────────────────────────────────────
new_case bogus "$DIVERGED,\"pr_plane_default\":\"codee\""
exists_on "$PRIV"; exists_on "$PUB"
run_mah --pr "$PR"
_assert_eq "bogus: refused" "1" "$RC"
_assert_contains "bogus: says why" "pr_plane_default" "$OUT"

# ── author: code plane ───────────────────────────────────────────────────────
new_case author_ok "$DIVERGED,\"pr_plane_default\":\"code\""
exists_on "$PUB"; author_of "$PUB" "Alice"; collab alice
run_mah --pr "$PR"
_assert_contains "author: collaborator (case-insensitive) trusted" "is in the trust set" "$OUT"

new_case author_boss "$DIVERGED,\"pr_plane_default\":\"code\""
exists_on "$PUB"; author_of "$PUB" "boss-user"; collab alice
run_mah --pr "$PR"
_assert_contains "author: boss trusted" "is in the trust set" "$OUT"

new_case author_out "$DIVERGED,\"pr_plane_default\":\"code\""
exists_on "$PUB"; author_of "$PUB" "stranger"; collab alice
run_mah --pr "$PR"
_assert_eq "author: outsider refused" "1" "$RC"
_assert_contains "author: names the author" "'stranger'" "$OUT"
_assert_contains "author: says labels do not change it" "labels do not change this" "$OUT"
_assert_not_contains "author: never reaches the label gate" "$NEXT_GATE" "$OUT"

new_case author_out_pinned "$DIVERGED"
exists_on "$PUB"; author_of "$PUB" "stranger"; collab alice
run_mah --pr "$PR" --plane code
_assert_eq "author: outsider refused with --plane code too" "1" "$RC"
_assert_contains "author: --plane code names the author" "'stranger'" "$OUT"

new_case author_lookup_fail "$DIVERGED,\"pr_plane_default\":\"code\""
exists_on "$PUB"; author_of "$PUB" "stranger"
run_mah --pr "$PR"
_assert_eq "author: failed trust lookup refuses" "1" "$RC"
_assert_contains "author: says the trust set could not be resolved" "could not resolve the trust set" "$OUT"

new_case author_lookup_fail_bot "$DIVERGED,\"pr_plane_default\":\"code\""
exists_on "$PUB"; author_of "$PUB" "bot-acct"
run_mah --pr "$PR"
_assert_contains "author: bot still trusted when the lookup fails (fail-closed base)" "is in the trust set" "$OUT"

new_case author_check_crash "$DIVERGED,\"pr_plane_default\":\"code\""
exists_on "$PUB"; author_of "$PUB" "alice"; collab alice
printf '{"repo":"%s","code_repo":"%s","discussion_repo":"%s","pr_plane_default":"code","plane_mirror":true}\n' "$PRIV" "$PUB" "$PRIV" \
  > "$ROOT/.autonomous-team/config.json"   # no bot_account: the trust module cannot even import
run_mah --pr "$PR"
_assert_eq "author: a crashing trust check refuses" "1" "$RC"
_assert_contains "author: says the check itself failed" "trust-set check itself failed" "$OUT"
_assert_not_contains "author: a crash is not reported as 'trusted'" "is in the trust set" "$OUT"

new_case author_unreadable "$DIVERGED,\"pr_plane_default\":\"code\""
exists_on "$PUB"; collab alice
run_mah --pr "$PR"
_assert_eq "author: unreadable author refuses" "1" "$RC"
_assert_contains "author: says it could not read the author" "could not read the author" "$OUT"

# ── overlay: private plane ───────────────────────────────────────────────────
new_case overlay_ok "$DIVERGED"
exists_on "$PRIV"
files_of "$PRIV" ".autonomous-team/PLAN.md" "CLAUDE.md"
run_mah --pr "$PR" --plane discussion
_assert_contains "overlay: overlay-only PR passes" "touches only overlay paths" "$OUT"
_assert_contains "overlay: and continues" "$NEXT_GATE" "$OUT"

new_case overlay_bad "$DIVERGED"
exists_on "$PRIV"
files_of "$PRIV" "CLAUDE.md" "apps/web/page.tsx" "packages/db/x.ts"
run_mah --pr "$PR" --plane discussion
_assert_eq "overlay: non-overlay PR refused" "1" "$RC"
_assert_contains "overlay: names the first path" "apps/web/page.tsx" "$OUT"
_assert_contains "overlay: names the second path" "packages/db/x.ts" "$OUT"
_assert_not_contains "overlay: does not blame an overlay path" "  CLAUDE.md" "$OUT"
_assert_not_contains "overlay: never reaches the label gate" "$NEXT_GATE" "$OUT"

new_case overlay_rename "$DIVERGED"
exists_on "$PRIV"
files_of "$PRIV" "CLAUDE.md" "apps/old-name.ts"
run_mah --pr "$PR" --plane discussion
_assert_contains "overlay: a plain product path is named" "apps/old-name.ts" "$OUT"

# A rename FROM a product path INTO an overlay path: the new name is overlay,
# but the PR deletes a product file, so it is refused and the old path named.
new_case overlay_rename_product_to_overlay "$DIVERGED"
exists_on "$PRIV"
rename_files_of "$PRIV" ".autonomous-team/moved.md" "apps/web/page.tsx"
run_mah --pr "$PR" --plane discussion
_assert_eq "overlay: rename product -> overlay is refused" "1" "$RC"
_assert_contains "overlay: names the product path it leaves" "apps/web/page.tsx" "$OUT"
_assert_not_contains "overlay: does not blame the overlay destination" "  .autonomous-team/moved.md" "$OUT"
_assert_not_contains "overlay: never reaches the label gate" "$NEXT_GATE" "$OUT"

# Control: a rename that stays inside the overlay passes.
new_case overlay_rename_overlay_to_overlay "$DIVERGED"
exists_on "$PRIV"
rename_files_of "$PRIV" ".autonomous-team/new.md" ".autonomous-team/old.md" "CLAUDE.md" "CLAUDE.md"
run_mah --pr "$PR" --plane discussion
_assert_contains "overlay: an overlay-to-overlay rename passes" "touches only overlay paths" "$OUT"

# And the reverse direction: overlay -> product path is refused on the new name.
new_case overlay_rename_overlay_to_product "$DIVERGED"
exists_on "$PRIV"
rename_files_of "$PRIV" "apps/web/new.tsx" ".autonomous-team/old.md"
run_mah --pr "$PR" --plane discussion
_assert_eq "overlay: rename overlay -> product is refused" "1" "$RC"
_assert_contains "overlay: names the product destination" "apps/web/new.tsx" "$OUT"

# ── overlay: GitHub's 3000-file listing cap ──────────────────────────────────
# The API returns at most 3000 files, so a list that long may be truncated and
# cannot prove the PR is overlay-only, however clean the part that was returned.
new_case overlay_cap_hit "$DIVERGED"
exists_on "$PRIV"
files_of "$PRIV" $(for i in $(seq 1 3000); do echo ".autonomous-team/f$i"; done)
run_mah --pr "$PR" --plane discussion
_assert_eq "overlay: a 3000-file PR is refused" "1" "$RC"
_assert_contains "overlay: says it hit the listing cap" "3000-file listing cap" "$OUT"
_assert_not_contains "overlay: never reaches the label gate at the cap" "$NEXT_GATE" "$OUT"
new_case overlay_cap_under "$DIVERGED"
exists_on "$PRIV"
files_of "$PRIV" $(for i in $(seq 1 2999); do echo ".autonomous-team/f$i"; done)
run_mah --pr "$PR" --plane discussion
_assert_contains "overlay: 2999 overlay files still pass" "touches only overlay paths" "$OUT"

new_case overlay_prefix_not_substring "$DIVERGED"
exists_on "$PRIV"
files_of "$PRIV" ".autonomous-team-evil/x" "xCLAUDE.md"
run_mah --pr "$PR" --plane discussion
_assert_eq "overlay: prefix and exact entries do not match by substring" "1" "$RC"
_assert_contains "overlay: names the near-miss prefix" ".autonomous-team-evil/x" "$OUT"

new_case overlay_absent "$DIVERGED"
exists_on "$PRIV"; files_of "$PRIV" "CLAUDE.md"
rm -f "$ROOT/scripts/ci/publish-denylist.local"
run_mah --pr "$PR" --plane discussion
_assert_eq "overlay: absent list refuses" "1" "$RC"
_assert_contains "overlay: names the list" "publish-denylist.local" "$OUT"

new_case overlay_malformed "$DIVERGED"
exists_on "$PRIV"; files_of "$PRIV" "CLAUDE.md"
printf 'CLAUDE.md\tops\napps/*\tops\n' > "$ROOT/scripts/ci/publish-denylist.local"
run_mah --pr "$PR" --plane discussion
_assert_eq "overlay: malformed list refuses" "1" "$RC"
_assert_contains "overlay: says malformed" "malformed" "$OUT"

new_case overlay_files_unreadable "$DIVERGED"
exists_on "$PRIV"
run_mah --pr "$PR" --plane discussion
_assert_eq "overlay: unreadable file list refuses" "1" "$RC"
_assert_contains "overlay: says it could not read the files" "could not read the changed files" "$OUT"

# Same-repo checkout with a non-overlay PR is untouched (no guard, no list needed)
new_case same_repo_untouched ""
exists_on "$PRIV"; files_of "$PRIV" "apps/web/page.tsx"
rm -f "$ROOT/scripts/ci/publish-denylist.local"
run_mah --pr "$PR"
_assert_contains "same repo: product PR not blocked by the overlay guard" "$NEXT_GATE" "$OUT"

# ── mirroring needs a complete configuration ────────────────────────────────
# The second repository has to be named in BOTH config files. Anything less is
# refused before any plane is resolved, so no API call is made.
PROJECT_HALF_FLIP=1 new_case half_flip_project "$DIVERGED,\"pr_plane_default\":\"code\""
exists_on "$PUB"; author_of "$PUB" "bot-acct"; collab alice
run_mah --pr "$PR"
_assert_eq "assert: code_repo missing from project.json refuses" "1" "$RC"
_assert_contains "assert: names project.json" "project.json" "$OUT"
_assert_contains "assert: says plane_mirror" "plane_mirror is only half configured" "$OUT"
_assert_eq "assert: refused before any gh call" "" "$(calls)"

new_case no_code_repo ",\"pr_plane_default\":\"code\",\"plane_mirror\":true"
exists_on "$PRIV"
run_mah --pr "$PR"
_assert_eq "assert: pr_plane_default with no code_repo refuses" "1" "$RC"
_assert_contains "assert: names config.json" "config.json" "$OUT"
_assert_eq "assert: no gh call either" "" "$(calls)"

new_case code_equals_discussion ",\"code_repo\":\"$PRIV\",\"pr_plane_default\":\"code\""
printf '{"repo":"%s","code_repo":"%s"}\n' "$PRIV" "$PRIV" > "$ROOT/.autonomous-team/project.json"
exists_on "$PRIV"
run_mah --pr "$PR"
_assert_eq "assert: code_repo equal to the Discussion repo refuses" "1" "$RC"
_assert_contains "assert: says it is the Discussion repo" "is the Discussion repo" "$OUT"

new_case files_disagree "$DIVERGED,\"pr_plane_default\":\"code\""
printf '{"repo":"%s","code_repo":"acme/other"}\n' "$PRIV" > "$ROOT/.autonomous-team/project.json"
exists_on "$PUB"
run_mah --pr "$PR"
_assert_eq "assert: config.json and project.json disagreeing refuses" "1" "$RC"
_assert_contains "assert: says they differ" "differs between config.json" "$OUT"

# an explicit --plane does not bypass the assertion: the configuration is wrong
PROJECT_HALF_FLIP=1 new_case half_flip_pinned "$DIVERGED,\"pr_plane_default\":\"code\""
exists_on "$PRIV"; files_of "$PRIV" "CLAUDE.md"
run_mah --pr "$PR" --plane discussion
_assert_eq "assert: also refuses when --plane pins a plane" "1" "$RC"

new_case unreadable_config "$DIVERGED"
printf '{"repo":' > "$ROOT/.autonomous-team/config.json"
run_mah --pr "$PR" --plane code
_assert_eq "assert: an unreadable config.json refuses" "1" "$RC"
_assert_eq "assert: before any gh call" "" "$(calls)"
_assert_contains "assert: names the file" "$ROOT/.autonomous-team/config.json is not valid JSON" "$OUT"
_assert_contains "assert: and the line" "line 1, column" "$OUT"

new_case overlay_no_files "$DIVERGED"
exists_on "$PRIV"
printf '[]\n' > "$FAKE/files.${PRIV//\//_}.$PR"
run_mah --pr "$PR" --plane discussion
_assert_eq "overlay: a list of no files refuses" "1" "$RC"
_assert_contains "overlay: says it lists none" "lists no changed file" "$OUT"

# ── off: a second repository without plane_mirror adds nothing ───────────────
MIRROR=0 new_case off_outsider "$DIVERGED"
exists_on "$PUB"; author_of "$PUB" "stranger"; collab alice
run_mah --pr "$PR" --plane code
_assert_contains "off: an outside author reaches the next gate as before" "$NEXT_GATE" "$OUT"
_assert_not_contains "off: no author lookup" "--json author" "$(calls)"

MIRROR=0 new_case off_private "$DIVERGED"
exists_on "$PRIV"; files_of "$PRIV" "apps/web/page.tsx"
run_mah --pr "$PR" --plane discussion
_assert_contains "off: a private product PR reaches the next gate" "$NEXT_GATE" "$OUT"
_assert_not_contains "off: no changed-files lookup for the guard" "/files --paginate" "$(calls)"

# ── a working copy that lost or broke the switch ─────────────────────────────
for value in '' ',"plane_mirror":false' ',"plane_mirror":"true"'; do
  MIRROR=0 new_case lost "$DIVERGED$value"
  default_branch '{"plane_mirror":true}'
  exists_on "$PUB"; author_of "$PUB" "stranger"; collab alice
  guards code
  _assert_eq "lost switch (${value:-missing}): the author guard refuses" "1" "$RC"
  run_mah --pr "$PR" --plane code
  _assert_not_contains "lost switch (${value:-missing}): the merge stops before the next gate" "$NEXT_GATE" "$OUT"
  files_of "$PRIV" "apps/web/page.tsx"
  guards discussion
  _assert_eq "lost switch (${value:-missing}): the overlay guard refuses" "1" "$RC"
done

MIRROR=0 new_case text_true_both "$DIVERGED,\"plane_mirror\":\"true\""
guards code
_assert_eq "a text \"true\" refuses whatever the default branch says" "1" "$RC"

MIRROR=0 new_case default_text "$DIVERGED"
default_branch '{"plane_mirror":"true"}'
guards code
_assert_eq "default branch with a text value refuses with two repositories" "1" "$RC"

MIRROR=0 new_case no_default "$DIVERGED"
no_default_branch
guards code
_assert_eq "no default branch, two repositories: refuses" "1" "$RC"
_assert_contains "no default branch: says why" "cannot be read (fetch origin" "$OUT"

new_case no_default_one_repo ""
no_default_branch
guards code
_assert_eq "no default branch, one repository: as before" "0" "$RC"
_assert_eq "no default branch, one repository: silent" "" "$OUT"

summary
