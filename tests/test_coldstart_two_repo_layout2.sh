#!/usr/bin/env bash
# tests/test_coldstart_two_repo_layout2.sh -- a fresh two-repository install in
# the installed layout: coldstart-unified.sh --code-repo writes both repos into
# config.json, project.json and the state folder's copy, a second run changes
# none of them, and a wrong pair stops before anything is written.
#
# No network: gh is a stand-in, first on PATH, that logs every call.
# HARD RULE: no `claude`, no /loop.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/coldstart-2r.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1: want [$2] got [$3]"; fi; }

mkdir -p "$T/bin" "$T/eng"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
[ "${1:-} ${2:-}" = "auth status" ] && exit 0
case "${1:-} ${2:-} ${4:-}" in
  "api repos/acme/plans .permissions.push"|"api repos/acme/code .permissions.push") echo true; exit 0 ;;
  "api repos/acme/readonly .permissions.push") echo false; exit 0 ;;
  "api repos/acme/plans .full_name") echo acme/plans; exit 0 ;;
esac
exit 1
STUB
chmod +x "$T/bin/gh"
for d in .claude scripts loop-bootstrap fx_engine hooks agents commands open-source engine schemas templates; do
  [[ -e "$REPO_ROOT/$d" ]] && cp -r "$REPO_ROOT/$d" "$T/eng/$d"
done
cp "$REPO_ROOT/requirements.txt" "$T/eng/" 2>/dev/null || true
mkdir -p "$T/eng/.venv/bin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/eng/.venv/bin/python3"; chmod +x "$T/eng/.venv/bin/python3"

fresh() { # case name
  D="$T/$1"
  mkdir -p "$D/repo" "$D/root" "$D/home"
  git -C "$D/repo" init -q -b main
  git -C "$D/repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  git -C "$D/repo" remote add origin https://github.com/acme/plans.git
  : > "$D/gh.log"
  # The fetch of the code remote goes to a local repo instead of github.com.
  git init -q --bare "$D/code.git"
  local blob tree commit
  blob="$(echo app | git -C "$D/repo" hash-object -w --stdin)"
  tree="$(printf '100644 blob %s\tapp.txt\n' "$blob" | git -C "$D/repo" mktree)"
  commit="$(git -C "$D/repo" -c user.name=t -c user.email=t@example.invalid commit-tree "$tree" -p HEAD -m app)"
  git -C "$D/repo" push -q "$D/code.git" "$commit:refs/heads/trunk"
  git init -q --bare "$D/plans.git"
  git -C "$D/repo" push -q "$D/plans.git" HEAD:refs/heads/main
  printf '[url "%s"]\n\tinsteadOf = https://github.com/acme/code.git\n' "$D/code.git" > "$D/home/.gitconfig"
}
remote() { git -C "$D/repo" config --get remote.code-plane.url 2>/dev/null || echo none; }
run() { # script args...
  local script="$1"; shift
  (
    unset LOOP_BOOTSTRAP_LAYOUT AUTONOMOUS_TEAM_STATE_DIR AUTONOMOUS_TEAM_REPO
    exec 0</dev/null
    timeout 300 env HOME="$D/home" COLDSTART_STATE_ROOT="$D/root" PATH="$T/bin:$PATH" GH_LOG="$D/gh.log" \
      GH_TOKEN=invalid GITHUB_TOKEN=invalid GH_HOST=invalid.localhost BOOTSTRAP_SKIP_TEAMLOG=1 \
      GIT_ALLOW_PROTOCOL=file \
      bash "$T/eng/scripts/$script" "$@" > "$D/out.log" 2>&1
  )
  RC=$?
}
unified() { run coldstart-unified.sh --repo acme/plans --path "$D/repo" --name widget --mode existing "$@"; }
key() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], "<unset>"))' "$1" "$2" 2>/dev/null || echo "<no file>"; }
files() { printf '%s\n' "$D/repo/.autonomous-team/config.json" "$D/repo/.autonomous-team/project.json" "$D/root/.widget-state/project.json"; }

echo "--- fresh two-repository install ---"
fresh good
unified --code-repo acme/code --code-default-branch trunk
[[ -d "$D/repo/.fulcrumaxe/engine" ]] && ok "installed layout" || { bad "no .fulcrumaxe/engine"; tail -20 "$D/out.log"; }
while read -r f; do
  n="${f#"$D"/}"
  check "$n repo" acme/plans "$(key "$f" repo)"
  check "$n code_repo" acme/code "$(key "$f" code_repo)"
  check "$n code_default_branch" trunk "$(key "$f" code_default_branch)"
  check "$n code_copy" True "$(key "$f" code_copy)"
done < <(files)
printf 'x\n' > "$D/repo/.env"; printf 'x\n' > "$D/repo/.env.local"; printf 'x\n' > "$D/repo/.env.example"
check ".env files are ignored, the example is not" ".env .env.local" \
  "$(git -C "$D/repo" check-ignore .env .env.local .env.example | tr '\n' ' ' | sed 's/ $//')"
rm "$D/repo/.env" "$D/repo/.env.local" "$D/repo/.env.example"
grep -q 'label.*acme/code' "$D/gh.log" && ok "labels asked for on the code repo" || bad "no label call for the code repo"

check "code-plane remote added" https://github.com/acme/code.git "$(remote)"
git -C "$D/repo" rev-parse -q --verify refs/remotes/code-plane/trunk >/dev/null && ok "and fetched" || bad "code-plane/trunk not fetched"

echo "--- what the cards and the spawn prompts tell an agent to run is there ---"
env HOME="$D/home" python3 "$REPO_ROOT/tests/two_repo_prompt_paths.py" "$D/repo" > "$D/prompts.log" 2>&1
check "spawn prompts" 0 "$?"; cat "$D/prompts.log"
env HOME="$D/home" python3 "$REPO_ROOT/tests/installed_text_paths.py" "$D/repo" 2 \
  "$REPO_ROOT/tests/installed_text_paths.known" > "$D/cards.log" 2>&1
check "agent cards, commands and protocol" 0 "$?"; cat "$D/cards.log"

echo "--- the first copy of the code into the plans repository ---"
# During the install the plans repository was out of reach (https is off here).
grep -q 'Repeat it with' "$D/out.log" && ok "a copy that cannot run says how to repeat it" || bad "no word about the copy"
# Now it is a local repo. Not set before: the install reads the origin address.
printf '[url "%s"]\n\tinsteadOf = https://github.com/acme/plans.git\n[user]\n\tname = t\n\temail = t@example.invalid\n' \
  "$D/plans.git" >> "$D/home/.gitconfig"
env HOME="$D/home" GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file \
  python3 -I "$D/repo/.fulcrumaxe/engine/scripts/lib/code_copy.py" "$D/repo" > "$D/copy.log" 2>&1
check "the installed engine copies" 0 "$?"
check "the code arrived" app "$(git -C "$D/plans.git" show main:app.txt 2>/dev/null)"
check "and the list of what is never published" 1 \
  "$(git -C "$D/plans.git" show main:.autonomous-team/plane-overlay.txt 2>/dev/null | grep -cx '/CLAUDE.md')"

echo "--- second run changes nothing ---"
before="$(files | xargs sha256sum)"
unified --code-repo acme/code --code-default-branch trunk
check "the three files are byte-identical" "$before" "$(files | xargs sha256sum)"

refused() { # description, code repo args...
  local desc="$1"; shift
  unified "$@"
  if [[ $RC -ne 0 && ! -e "$D/repo/.autonomous-team" && ! -e "$D/repo/.fulcrumaxe" ]] \
     && ! grep -qE '^(label|issue) ' "$D/gh.log"; then
    ok "$desc"
  else
    bad "$desc (rc=$RC)"; tail -5 "$D/out.log"
  fi
}
echo "--- uninstall leaves the project as it was before the install ---"
# Two things stay: the backlog under epics/ is the project's, and the ignore lines
# hide records that stay.
whole() { (cd "$D/repo" && find . \( -path ./.git -o -path ./.autonomous-team -o -path ./epics -o -path ./.gitignore \) -prune -o -type d -print -o -type f -exec sha256sum {} + | LC_ALL=C sort); }
fresh again
before="$(whole)"
unified --code-repo acme/code --code-default-branch trunk
env HOME="$D/home" PATH="$T/bin:$PATH" GH_LOG="$D/gh.log" bash "$D/repo/.fulcrumaxe/engine/scripts/uninstall-engine.sh" \
  --engine-root "$T/eng" --apply > "$D/uninstall.log" 2>&1
check "uninstall" 0 "$?"
[[ "$(whole)" == "$before" ]] && ok "the tree is as before" \
  || { bad "the tree differs"; diff <(printf '%s\n' "$before") <(whole) | head -20; grep -v '^  \.fulcrumaxe' "$D/uninstall.log" | tail -30; }
grep -q "\.gitignore: the engine's section stays" "$D/uninstall.log" && ok "the ignore lines that stay are named" \
  || bad "the ignore lines stay without a word"
grep -q "not touched: epics/" "$D/uninstall.log" && ok "the backlog that stays is named" \
  || bad "epics/ stays without a word"

echo "--- refused before anything is created ---"
fresh same; refused "both names equal" --code-repo ACME/Plans --code-default-branch main
fresh norepo; refused "code repo missing" --code-default-branch main
fresh nobranch; refused "branch missing" --code-repo acme/code
fresh gone; refused "code repo not reachable" --code-repo acme/nothere --code-default-branch main
fresh ro; refused "no push access to the code repo" --code-repo acme/readonly --code-default-branch main

fresh other; git -C "$D/repo" remote add code-plane https://github.com/acme/elsewhere.git
refused "a code-plane remote that points elsewhere" --code-repo acme/code --code-default-branch main
check "and it is left as it was" https://github.com/acme/elsewhere.git "$(remote)"

echo "--- coldstart.sh on its own refuses the same way ---"
fresh direct
run coldstart.sh --path "$D/repo" --name widget --mode existing --code-repo acme/nothere --code-default-branch main
[[ $RC -ne 0 && ! -e "$D/repo/.autonomous-team" ]] && ok "stops before writing" || bad "rc=$RC"

echo ""
echo "coldstart two-repo, installed layout: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
