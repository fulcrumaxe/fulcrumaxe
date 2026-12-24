#!/usr/bin/env bash
# tests/test_coldstart_code_plane.sh — `coldstart.sh --code-repo --code-default-branch`
# (two-repo mode): both config files written, idempotent, status event,
# input validation, and no change at all without the flags.
#
# No network: `gh` is a stub that fails; state lives in a temp dir; the engine
# scripts are copied so the dependency step finds no package manifests.
#
# HARD RULE: Do NOT call `claude`, `claude -p`, `_start_loop_run`, or trigger /loop.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0
ok()  { echo "  [OK] $1";   PASS=$((PASS + 1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

T="$(mktemp -d "${TMPDIR:-/tmp}/coldstart-cp.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/eng"
printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/gh"
chmod +x "$T/bin/gh"
for d in scripts loop-bootstrap fx_engine hooks; do cp -r "$REPO_ROOT/$d" "$T/eng/$d"; done
ENG="$T/eng"

ANS="$T/ans.json"
python3 -I - "$ANS" <<'PYEOF'
import json, sys
json.dump({
  "identity": {"project_name": "demo", "boss_github_username": "demo-owner"},
  "stack": {"primary_language": "python"},
  "deploy": {"ci_provider": "github"},
  "autonomy": {"agent_spawn_level": "2"},
  "mission": {"product_vision": "a demo"},
}, open(sys.argv[1], "w"))
PYEOF

new_sb() {
  SB="$T/sb"
  rm -rf "$SB"
  mkdir -p "$SB/repo" "$SB/root" "$SB/home"
  git -C "$SB/repo" init -q -b main
  git -C "$SB/repo" remote add origin https://github.com/acme/private-twin.git
  git -C "$SB/repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  : > "$SB/status.txt"
}

# run_cs [extra coldstart args] — non-interactive run; rc in $RC.
run_cs() {
  timeout 120 env HOME="$SB/home" COLDSTART_STATE_ROOT="$SB/root" PATH="$T/bin:$PATH" \
    GH_TOKEN=invalid GITHUB_TOKEN=invalid GH_HOST=invalid.localhost \
    bash "$ENG/scripts/coldstart.sh" --non-interactive --answers-file "$ANS" \
    --status-fd 3 --path "$SB/repo" --name demo --repo-visibility private "$@" \
    3>>"$SB/status.txt" >"$SB/out.log" 2>"$SB/err.log"
  RC=$?
}

key() { # FILE KEY
  [[ -f "$1" ]] || { echo "<unset>"; return 0; }
  python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], "<unset>"))' "$1" "$2"
}
TEAM() { echo "$SB/repo/.autonomous-team"; }

echo "== flags write both files"
new_sb
run_cs --code-repo acme/product --code-default-branch trunk
[[ $RC -eq 0 ]] && ok "run exits 0" || bad "run exited $RC: $(tail -3 "$SB/err.log")"
for f in config.json project.json; do
  P="$(TEAM)/$f"
  [[ "$(key "$P" code_repo)" == "acme/product" ]] && ok "$f code_repo" || bad "$f code_repo=$(key "$P" code_repo)"
  [[ "$(key "$P" discussion_repo)" == "acme/private-twin" ]] && ok "$f discussion_repo" || bad "$f discussion_repo=$(key "$P" discussion_repo)"
  [[ "$(key "$P" pr_plane_default)" == "code" ]] && ok "$f pr_plane_default" || bad "$f pr_plane_default=$(key "$P" pr_plane_default)"
  [[ "$(key "$P" code_default_branch)" == "trunk" ]] && ok "$f code_default_branch" || bad "$f code_default_branch=$(key "$P" code_default_branch)"
  [[ "$(key "$P" code_branch_prefix)" == "fx/" ]] && ok "$f code_branch_prefix" || bad "$f code_branch_prefix=$(key "$P" code_branch_prefix)"
  [[ "$(key "$P" code_copy)" == "True" ]] && ok "$f code_copy" || bad "$f code_copy=$(key "$P" code_copy)"
  [[ "$(key "$P" repo)" == "acme/private-twin" ]] && ok "$f repo unchanged" || bad "$f repo=$(key "$P" repo)"
done
grep -qx 'step=code_plane state=ok' "$SB/status.txt" && ok "status event emitted" || bad "no code_plane status line: $(cat "$SB/status.txt")"
[[ "$(grep -c 'step=code_plane' "$SB/status.txt")" == 1 ]] && ok "exactly one event" || bad "event count"

echo "== idempotent"
H1="$(sha256sum "$(TEAM)/config.json" "$(TEAM)/project.json")"
: > "$SB/status.txt"
run_cs --code-repo acme/product --code-default-branch trunk
H2="$(sha256sum "$(TEAM)/config.json" "$(TEAM)/project.json")"
[[ $RC -eq 0 && "$H1" == "$H2" ]] && ok "second run leaves both files byte-identical" || bad "rc=$RC, files changed"

echo "== no flags: nothing changes"
new_sb
run_cs
[[ $RC -eq 0 ]] && ok "run exits 0" || bad "rc=$RC: $(tail -3 "$SB/err.log")"
for f in config.json project.json; do
  for k in code_repo discussion_repo pr_plane_default code_default_branch code_branch_prefix code_copy; do
    [[ "$(key "$(TEAM)/$f" $k)" == "<unset>" ]] || bad "$f has $k without flags"
  done
done
ok "no two-repo keys without the flags"
grep -q code_plane "$SB/status.txt" && bad "status event without flags" || ok "no status event without flags"

echo "== validation refuses, writes nothing"
expect_refused() { # DESC args...
  local desc="$1"; shift
  new_sb
  run_cs "$@"
  if [[ $RC -ne 0 && ! -e "$SB/repo/.autonomous-team" ]]; then ok "$desc"; else bad "$desc (rc=$RC, team dir present: $([[ -e "$SB/repo/.autonomous-team" ]] && echo yes || echo no))"; fi
}
expect_refused "bad slug (no slash)" --code-repo product --code-default-branch main
expect_refused "bad slug (extra segment)" --code-repo a/b/c --code-default-branch main
expect_refused "bad slug (shell chars)" --code-repo 'a/b;rm' --code-default-branch main
expect_refused "slug with dotdot" --code-repo ../x --code-default-branch main
expect_refused "refs/-prefixed branch" --code-repo acme/product --code-default-branch refs/heads/main
expect_refused "branch with dotdot" --code-repo acme/product --code-default-branch a..b
expect_refused "branch with leading dash" --code-repo acme/product --code-default-branch -x
expect_refused "branch with space" --code-repo acme/product --code-default-branch 'a b'
expect_refused "repo flag alone" --code-repo acme/product
expect_refused "branch flag alone" --code-default-branch main

echo "== code repo equal to the installed repo is refused"
new_sb
run_cs --code-repo ACME/Private-Twin --code-default-branch main
if [[ $RC -ne 0 && "$(key "$(TEAM)/config.json" code_repo)" == "<unset>" ]] && grep -q 'step=code_plane state=failed' "$SB/status.txt"; then
  ok "same repo refused, failure reported, nothing written"
else
  bad "same-repo case: rc=$RC status=$(cat "$SB/status.txt")"
fi

echo "== flipped value is rewritten, not stuck"
new_sb
run_cs --code-repo acme/product --code-default-branch main
run_cs --code-repo acme/product2 --code-default-branch dev
[[ "$(key "$(TEAM)/project.json" code_repo)" == "acme/product2" && "$(key "$(TEAM)/config.json" code_default_branch)" == "dev" ]] \
  && ok "changed flags take effect on a re-run" || bad "stale values after re-run"

echo "== symlinks are never followed"
# A planted config.json.tmp -> victim, a symlinked config.json, a symlinked
# project.json.tmp and a symlinked .autonomous-team dir are all refused, and
# the victim is left byte-for-byte alone.
symlink_case() { # DESC SETUP-FUNCTION
  local desc="$1" setup="$2" before after
  new_sb
  run_cs                       # a normal install first, so both files exist
  VICTIM="$T/victim.txt"; printf 'precious\n' > "$VICTIM"
  "$setup"
  before="$(sha256sum "$VICTIM")"
  run_cs --code-repo acme/product --code-default-branch main
  after="$(sha256sum "$VICTIM")"
  if [[ $RC -ne 0 && "$before" == "$after" ]]; then
    ok "$desc"
  else
    bad "$desc (rc=$RC, victim $([[ "$before" == "$after" ]] && echo intact || echo CHANGED))"
  fi
}
plant_tmp_config()  { ln -s "$VICTIM" "$(TEAM)/config.json.tmp"; }
plant_tmp_project() { ln -s "$VICTIM" "$(TEAM)/project.json.tmp"; }
plant_target()      { rm -f "$(TEAM)/config.json"; ln -s "$VICTIM" "$(TEAM)/config.json"; }
plant_dir()         { mv "$(TEAM)" "$SB/real-team"; ln -s "$SB/real-team" "$(TEAM)"; }
symlink_case "symlink at config.json.tmp is refused, victim untouched" plant_tmp_config
symlink_case "symlink at project.json.tmp is refused, victim untouched" plant_tmp_project
symlink_case "symlinked config.json is refused, victim untouched" plant_target
symlink_case "symlinked .autonomous-team dir is refused" plant_dir

echo "== file mode kept, no temp files left"
new_sb
run_cs --code-repo acme/product --code-default-branch main
chmod 600 "$(TEAM)/config.json"
run_cs --code-repo acme/product --code-default-branch dev
[[ "$(stat -c %a "$(TEAM)/config.json")" == "600" ]] && ok "config.json keeps mode 600" || bad "mode changed: $(stat -c %a "$(TEAM)/config.json")"
! ls "$(TEAM)" | grep -qE '\.(new|tmp)$' && ok "no temp files left behind" || bad "temp files left: $(ls "$(TEAM)")"

echo "== a code-plane remote that points elsewhere is named without its token"
git init -q "$T/tok"
git -C "$T/tok" remote add code-plane "https://someone:made-up-token@github.com/acme/elsewhere.git"
msg="$(bash -c 'source "$1" && coldstart_code_plane_remote_check "$2" acme/product' _ \
  "$ENG/scripts/lib/coldstart-code-plane.sh" "$T/tok" 2>&1)"
rc=$?
if [[ $rc -eq 1 && "$msg" == *"https://github.com/acme/elsewhere.git"* && "$msg" != *made-up-token* && "$msg" != *someone* ]]; then
  ok "refused, address printed without user and token"
else
  bad "rc=$rc: $msg"
fi

echo ""
echo "passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]
