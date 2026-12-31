#!/usr/bin/env bash
# tests/test_engine_update.sh -- an installed two-repository project takes a
# newer engine with update-apply.sh: preview, apply, a short summary with the
# line that commits it, no copies of files nobody touched, and start-the-day
# printing the same line while the update is uncommitted. No network: gh and
# claude are stubs, the repositories are local.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
T="$(mktemp -d)"; T="$(readlink -f "$T")"
trap 'rm -rf "$T"' EXIT
D="$T/p"; OLD="$T/old"; NEW="$T/new"
mkdir -p "$T/bin" "$T/tmp" "$D/repo" "$D/root" "$D/home" "$OLD"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" = "auth status" ] && exit 0
case "${1:-} ${2:-} ${4:-}" in
  "api repos/acme/plans .permissions.push"|"api repos/acme/code .permissions.push") echo true; exit 0 ;;
  "api repos/acme/plans .full_name") echo acme/plans; exit 0 ;;
esac
exit 1
STUB
printf '#!/bin/sh\necho "the claude CLI must not run in this test" >&2\nexit 97\n' > "$T/bin/claude"
chmod +x "$T/bin/gh" "$T/bin/claude"

unset LOOP_BOOTSTRAP_LAYOUT FX_LAYOUT FX_PROJECT_ROOT FX_ENGINE_DIR AUTONOMOUS_TEAM_STATE_DIR AUTONOMOUS_TEAM_REPO FULCRUMAXE_ENGINE_ROOT
export HOME="$D/home" COLDSTART_STATE_ROOT="$D/root" TMPDIR="$T/tmp" PATH="$T/bin:$PATH"
export GH_TOKEN=invalid GITHUB_TOKEN=invalid GH_HOST=invalid.localhost BOOTSTRAP_SKIP_TEAMLOG=1 GIT_ALLOW_PROTOCOL=file FX_SKIP_MEMORY_SEED=1

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | tail -12 | sed 's/^/        /'; }
has() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1" "$2"; fi; }
hasnt() { if grep -qF -- "$3" <<<"$2"; then bad "$1" "$2"; else ok "$1"; fi; }
git config --global user.name t; git config --global user.email t@example.invalid

# An engine tree as a repository of its own, with a stand-in interpreter so the
# setup step installs no packages.
engine() {
  git -C "$ROOT" ls-files -z | (cd "$ROOT" && tar --null -T - -cf -) | tar -C "$1" -xf -
  git -C "$1" init -q -b main; git -C "$1" add -A; git -C "$1" commit -qm "The engine as installed"
  mkdir -p "$1/.venv/bin"; printf '#!/bin/sh\nexit 0\n' > "$1/.venv/bin/python3"; chmod +x "$1/.venv/bin/python3"
}
engine "$OLD"

git -C "$D/repo" init -q -b main; git -C "$D/repo" commit -q --allow-empty -m init
git -C "$D/repo" remote add origin https://github.com/acme/plans.git
git init -q --bare "$D/code.git"; git init -q --bare -b main "$D/plans.git"
blob="$(echo app | git -C "$D/repo" hash-object -w --stdin)"
tree="$(printf '100644 blob %s\tapp.txt\n' "$blob" | git -C "$D/repo" mktree)"
git -C "$D/repo" push -q "$D/code.git" "$(git -C "$D/repo" commit-tree "$tree" -p HEAD -m app):refs/heads/trunk"
git -C "$D/repo" push -q "$D/plans.git" HEAD:refs/heads/main
git config --global "url.$D/code.git.insteadOf" https://github.com/acme/code.git

echo "install, then the person's own changes"
if ! COLDSTART_STATE_ROOT="$D/root" timeout 600 bash "$OLD/scripts/coldstart-unified.sh" --repo acme/plans --path "$D/repo" --name widget \
    --mode existing --code-repo acme/code --code-default-branch trunk </dev/null > "$T/install.log" 2>&1; then
  bad "install" "$(cat "$T/install.log")"; echo "Results: $PASS passed, $FAIL failed"; exit 1
fi
git config --global "url.$D/plans.git.insteadOf" https://github.com/acme/plans.git
E="$D/repo/.fulcrumaxe/engine"
python3 -I "$E/scripts/lib/code_copy.py" "$D/repo" > "$T/copy.log" 2>&1
printf '\nMY RULE: run the linter first.\n' >> "$D/repo/.claude/agents/fx-executor.md"
git -C "$D/repo" add -A && git -C "$D/repo" commit -qm "Add the engine and a rule"
git -C "$D/repo" pull -q --rebase origin main && git -C "$D/repo" push -q origin main && ok "installed and pushed" || bad "push of the install"

# The newer engine: an ordinary script, the update script itself (it is running
# while it is replaced), two role cards and the version.
git clone -q "$OLD" "$NEW"
mkdir -p "$NEW/.venv/bin"; cp "$OLD/.venv/bin/python3" "$NEW/.venv/bin/python3"
sed -i '2i # A line the newer engine added.' "$NEW/scripts/update-apply.sh" "$NEW/scripts/update-check.sh"
for card in executor code-reviewer; do printf '\nNEW TEXT for %s.\n' "$card" >> "$NEW/.claude/agents/$card.md"; done
echo 9.9.9 > "$NEW/engine/VERSION"
git -C "$NEW" commit -qam "Teach the reviewer something new"
NEWSHA="$(git -C "$NEW" rev-parse HEAD)"
export UPDATE_CHECK_UPSTREAM_CMD="[ \"\$UPDATE_CHECK_BASELINE_SHA\" = $NEWSHA ] && echo 0 || echo 1"

echo "preview"
cd "$D/repo" || exit 1
out="$(timeout 400 bash "$NEW/scripts/update-apply.sh" --engine-root "$NEW" --project "$D/repo" </dev/null 2>&1)"; rc=$?
[ "$rc" = 10 ] && ok "an engine outside the project previews it" || bad "preview rc=$rc" "$out"
has "the line to run again names the project" "$out" "--project \"$D/repo\""
wrote="$(git status --porcelain | grep -v ' .autonomous-team/update-preview.json$')"
[ -z "$wrote" ] && ok "nothing written but the preview's own note" || bad "the preview wrote" "$wrote"

echo "apply, with the project's own script"
out="$(timeout 600 bash "$E/scripts/update-apply.sh" --engine-root "$NEW" </dev/null 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "applied" || bad "apply rc=$rc" "$out"
summary="$(sed -n '/=== Summary ===/,$p' <<<"$out")"
grep -q 'bash .*scripts/bootstrap-deps.sh$' <<<"$summary" \
  && echo "  [OK] the summary names the command that installs dependencies" \
  || { echo "  [FAIL] no dependency command in the summary: $summary"; exit 1; }
has "the summary says what is new" "$summary" "Teach the reviewer something new"
has "it names the kept card and how to compare" "$summary" "diff \"$NEW/.claude/agents/executor.md\" .claude/agents/fx-executor.md"
has "it gives the line that commits" "$summary" "Run: python3 -I $E/scripts/lib/two_repo_gate.py push"
grep -q 'MY RULE' .claude/agents/fx-executor.md && ok "the changed card is kept" || bad "the changed card was replaced"
grep -q 'NEW TEXT' .claude/agents/fx-code-reviewer.md && ok "the other card is new" || bad "the card was not updated"
copies="$(find .autonomous-team/adopted-originals -type f -name '*update-*.sh' -o -type f -name 'fx-code-reviewer.md' 2>/dev/null)"
[ -z "$copies" ] && ok "no copies of files nobody touched" || bad "copied" "$copies"
[ ! -e .github/workflows/fulcrumaxe-ci.yml ] && ok "no CI workflow in the plans repository" || bad "a CI workflow appeared"

echo "start-the-day before the commit"
out="$(timeout 400 bash "$E/scripts/start-the-day.sh" </dev/null 2>&1)"; rc=$?
[ "$rc" != 0 ] && ok "it stops" || bad "it went on" "$out"
has "it says an update waits and prints the line" "$out" "Run: python3 -I $E/scripts/lib/two_repo_gate.py push"

echo "the printed line"
cmd="$(sed -n 's/^Run: //p' <<<"$summary")"
out="$(timeout 400 bash -c "$cmd" </dev/null 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "it runs" || bad "commit line rc=$rc" "$out"
# The code copy may follow it, so look past the newest commit.
has "the commit is named for the version" "$(git --git-dir="$D/plans.git" log -3 --format=%s main)" "Update the engine to 9.9.9 (${NEWSHA:0:7})"
out="$(timeout 400 bash "$E/scripts/start-the-day.sh" </dev/null 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "start-the-day passes afterwards" || bad "start-the-day rc=$rc" "$out"

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
