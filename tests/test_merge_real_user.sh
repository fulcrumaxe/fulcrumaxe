#!/usr/bin/env bash
# tests/test_merge_real_user.sh -- the merge wrapper as a person runs it: an
# installed project, a real Gate 1 receipt, and NOTHING set that the other suites
# set (no test mode, no mock variable). Every run starts from `env -i`.
#
#   bash tests/test_merge_real_user.sh
#
# `gh` is a stand-in that answers as GitHub does and only records the merge call.
# It is first on PATH, the run stops before the wrapper if it is not the one that
# would be found, and the clean environment holds no token and its own HOME.
# No network: the project's origin is a local bare repository.
set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(readlink -f "$(mktemp -d)")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/tmp" "$WORK/home" "$WORK/stub" "$WORK/ghcfg"

SLUG="acme/widget"
P="$WORK/project"
LAYOUT="${FX_TEST_LAYOUT:-1}"
E="$P"; [ "$LAYOUT" = 2 ] && E="$P/.fulcrumaxe/engine"
ORIGIN="$WORK/origin.git"
STUB="$WORK/stub"
OTHER_SHA="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

# The stand-in's state lives in $STUB: head, labels, checks. It finds it from its
# own place, so no variable has to reach it.
cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
# fx-test-gh
W="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"; S="$W/stub"
A="$*"
printf '%s\n' "${A//$'\n'/ }" >> "$S/calls"
head_now="$(cat "$S/head" 2>/dev/null)"
other=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
# A push that arrives right after GitHub answered a call containing $S/push_after.
pushed() {
  local at; at="$(cat "$S/push_after" 2>/dev/null)"
  if [ -n "$at" ] && [[ "$A" == *"$at"* ]]; then echo "$other" > "$S/head"; rm -f "$S/push_after"; fi
}
trap pushed EXIT
case "$A" in
  --fx-marker) echo "fx-test-gh stand-in" ;;
  "auth status"*) echo "Logged in to github.com account example-bot" ;;
  "auth token"*) echo faketoken ;;
  "api user"*) if [[ "$A" == *jq* ]]; then echo example-bot; else echo '{"login":"example-bot"}'; fi ;;
  "api -i repos/acme/widget/actions/variables/CI_DISABLED"*)
    printf 'HTTP/2.0 404 Not Found\r\n\r\n{"message":"Not Found"}\n'; exit 1 ;;
  "api repos/acme/widget/pulls/77 --jq .number") echo 77 ;;
  "api repos/acme/widget/pulls/77 --jq .head.sha") echo "$head_now" ;;
  *"/pulls/77/files"*'"F:"'*) echo F:README.md ;;
  *"/pulls/77/files"*) echo "1 0 0" ;;
  *"actions/runs?head_sha="*) echo "1 1 0" ;;
  *"contents/.github/workflows/"*) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  *"protection/required_status_checks"*|*"rules/branches/"*) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  *"/check-runs"*)
    printf '[{"name":"test","status":"completed","conclusion":"%s","app":{"slug":"github-actions"},"html_url":""}]\n' \
      "$(cat "$S/checks")" ;;
  *"/issues/77/timeline"*)
    printf '2026-01-01T00:00:00Z\tcommitted\t\t\n'
    while IFS= read -r l; do printf '2026-01-02T00:00:00Z\tlabeled\t%s\t1\n' "$l"; done < "$S/labels" ;;
  "api repos/acme/widget/branches/main"*) git --git-dir="$W/origin.git" rev-parse main ;;
  *compare/*) echo 0 ;;
  "api repos/acme/widget --jq .full_name") echo acme/widget ;;
  "api repos/acme/widget/actions/workflows"*) echo 1 ;;
  "api -X PATCH"*) echo '{}' ;;
  "repo view"*defaultBranchRef*) echo main ;;
  "pr view"*"--json files,changedFiles"*) echo '{"files":[{"path":"README.md"}],"changedFiles":1}' ;;
  "pr view"*"--json changedFiles"*) echo 1 ;;
  "pr view"*"--json headRefOid"*) echo "$head_now" ;;
  "pr view"*"--json body"*) printf 'Gate 1: PASS\nGate 2: PASS\nCloses D#4200\n' ;;
  "pr view"*"--json labels"*) cat "$S/labels" ;;
  "pr view"*"--json headRefName"*) echo add-thing ;;
  "pr view"*"--json mergeable"*) echo "MERGEABLE|CLEAN" ;;
  "pr view"*"--json baseRefName"*) echo main ;;
  "pr view"*"--json baseRefOid"*) printf '%s\tmain\n' "$(git --git-dir="$W/origin.git" rev-parse main)" ;;
  "pr diff"*) echo README.md ;;
  "pr merge"*)
    # $S/answer_409: GitHub refuses once; "push" means the branch had moved.
    if [ -f "$S/answer_409" ]; then
      echo "${A//$'\n'/ }" >> "$S/answered_409"
      [ "$(cat "$S/answer_409")" != push ] || echo "$other" > "$S/head"
      rm -f "$S/answer_409"
      echo "GraphQL: Head branch was modified. Review and try the merge again." >&2
      exit 1
    fi
    echo "${A//$'\n'/ }" >> "$S/merged" ;;
  "pr list"*|"issue list"*) echo '[]' ;;
  "issue "*|"label "*) ;;
  *graphql*"discussion(number"*"--jq .data.repository.discussion.id"*) echo D_1 ;;
  *graphql*"discussion(number"*) echo '{"data":{"repository":{"discussion":{"id":"D_1","number":4200,"title":"walk","body":"walk task","author":{"__typename":"User","login":"example-owner","id":"U_1"},"labels":{"nodes":[]},"lastEditedAt":null,"editor":null,"userContentEdits":{"totalCount":0,"nodes":[]},"comments":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}}' ;;
  *graphql*) echo '{"data":{"repository":{"hasDiscussionsEnabled":true,"discussions":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}' ;;
  *) echo "unhandled: $A" >> "$S/unhandled"; exit 1 ;;
esac
EOF
printf '#!/bin/sh\n[ "$1" = mcp ] || echo "claude $*" >> "%s"\nexit 97\n' "$WORK/claude-calls" > "$WORK/bin/claude"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/ps"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/ss"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/pkill"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/pgrep"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/systemctl"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/tmux"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/crontab"
printf '#!/bin/sh\nexit 7\n' > "$WORK/bin/curl"
cat > "$WORK/bin/ssh-stub" <<'EOF'
#!/usr/bin/env bash
cmd="${!#}"
exec "${cmd%% *}" "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/origin.git"
EOF
chmod +x "$WORK"/bin/*
printf '[user]\n\tname = ci\n\temail = ci@example.invalid\n' > "$WORK/home/.gitconfig"

# What a person's shell has and no more. Extra words are VAR=value, then a command.
CLEAN=(env -i "HOME=$WORK/home" "PATH=$WORK/bin:$PATH" "TMPDIR=$WORK/tmp" "GH_CONFIG_DIR=$WORK/ghcfg"
  "LANG=C.UTF-8" "LC_ALL=C.UTF-8" "GIT_SSH_COMMAND=$WORK/bin/ssh-stub" "GIT_SSH_VARIANT=simple")

# A bash built without completion, as in a nix dev shell.
echo 'enable -n compgen 2>/dev/null; true' > "$WORK/no-compgen.sh"

PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; [ -s "$WORK/run.log" ] && tail -15 "$WORK/run.log" | sed 's/^/        /'; }

# Stop before anything runs if the gh that would be found is not the stand-in.
stand_in_or_stop() {
  local found mark
  found="$("${CLEAN[@]}" "$@" bash -c 'command -v gh')"
  mark="$("${CLEAN[@]}" "$@" bash -c 'gh --fx-marker')"
  if [[ "$found" != "$WORK/bin/gh" || "$mark" != "fx-test-gh stand-in" ]]; then
    echo "STOP: the gh that would run is '$found', not the stand-in. The wrapper was not started." >&2
    exit 1
  fi
  rm -f "$STUB/calls"
}

# ── An installed project and one pull request head ───────────────────────────
stand_in_or_stop
echo success > "$STUB/checks"; echo code-review-passed > "$STUB/labels"
die() { echo "setup failed: $1" >&2; [ -f "${2:-}" ] && tail -25 "$2" >&2; exit 1; }
in_project() { ( cd "$P" && "${CLEAN[@]}" "$@" ); }
git init -q --bare "$ORIGIN" || die "origin"
git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main || die "origin head"
mkdir -p "$P" || die "project folder"
in_project git init -q -b main . || die "project repository"
printf '# my project\n' > "$P/README.md"
in_project git config gc.auto 0 || die "git config"
in_project git add -A || die "add"
in_project git commit -q -m base || die "first commit"
in_project FX_SKIP_MEMORY_SEED=1 BOOTSTRAP_SKIP_TEAMLOG=1 PYTHONDONTWRITEBYTECODE=1 \
  bash "$SRC/loop-bootstrap/bootstrap.sh" --repo "$SLUG" --layout "$LAYOUT" "$P" > "$WORK/boot.log" 2>&1 \
  || die "install" "$WORK/boot.log"
mkdir -p "$P/.venv/bin" && ln -s "$(command -v python3)" "$P/.venv/bin/python3"
in_project git add -A || die "add"
in_project git commit -q -m "install the engine" || die "commit of the install"
in_project git remote add origin "git@github.com:$SLUG.git" || die "remote"
in_project git push -q origin main || die "push"
coldstart() {
  in_project COLDSTART_STATE_ROOT="$WORK/home" PYTHONDONTWRITEBYTECODE=1 \
    bash "$E/scripts/coldstart.sh" --path "$P" --name widget --mode existing > "$WORK/coldstart.log" 2>&1 \
    || die "coldstart" "$WORK/coldstart.log"
}
coldstart
python3 - "$P/.autonomous-team/config.json" <<'PY' || die "owner settings"
import json, sys
d = json.load(open(sys.argv[1]))
d.update(boss_github_username="example-owner", bot_account="example-bot", tests={"command": ["true"]})
json.dump(d, open(sys.argv[1], "w"), indent=2)
PY
coldstart
in_project git add -A || die "add"
in_project git commit -q -m coldstart || die "commit after coldstart"
in_project git push -q origin main || die "push"

"${CLEAN[@]}" git clone -q "$P" "$WORK/pr-tree" || die "pull request tree"
printf 'change\n' >> "$WORK/pr-tree/README.md"
"${CLEAN[@]}" git -C "$WORK/pr-tree" commit -q -am change || die "pull request commit"
HEAD_SHA="$("${CLEAN[@]}" git -C "$WORK/pr-tree" rev-parse HEAD)"
echo "$HEAD_SHA" > "$STUB/head"
in_project bash "$E/scripts/gate1-invoke.sh" --pr 77 --tree "$WORK/pr-tree" --pr-head-sha "$HEAD_SHA" > "$WORK/gate1.log" 2>&1 \
  || die "gate 1" "$WORK/gate1.log"
RECEIPT="$(find "$WORK/home" -path "*/gate1-receipts/acme__widget/77-$HEAD_SHA.json" | head -1)"
[ -n "$RECEIPT" ] || die "no receipt file was written" "$WORK/gate1.log"

MERGE_LINE="pr merge --squash --match-head-commit $HEAD_SHA --delete-branch 77 --repo $SLUG"

# The pull request as it was after Gate 1, and no trace of an earlier run.
reset() {
  rm -f "$STUB/calls" "$STUB/merged" "$STUB/unhandled" "$STUB/push_after" "$STUB/answer_409" "$STUB/answered_409"
  find "$P" -path '*/hook-events/done/*.json' -delete
  echo success > "$STUB/checks"; echo code-review-passed > "$STUB/labels"; echo "$HEAD_SHA" > "$STUB/head"
}

# wrapper [VAR=value ...]: run the merge wrapper in the clean environment.
wrapper() {
  stand_in_or_stop "$@"
  in_project "$@" bash "$E/scripts/merge-and-hook.sh" --pr 77 > "$WORK/run.log" 2>&1
}

# The gh calls up to and including the first merge call, without clock times.
calls_to_merge() {
  sed '/^pr merge /q' "$STUB/calls" | sed -E 's/\[[0-9]{2}:[0-9]{2}\]//g; s/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z//g'
}

merged_once() {
  local rc="$1" name="$2"
  if [ "$rc" -ne 0 ]; then fail "$name: the wrapper exited $rc"; return 1; fi
  if [ "$(cat "$STUB/merged" 2>/dev/null)" != "$MERGE_LINE" ]; then
    fail "$name: not exactly one merge call for pull request 77, $SLUG and the tested commit (got: $(cat "$STUB/merged" 2>/dev/null))"
    return 1
  fi
  if ! grep -q '\[post-merge-hook\] Done\.' "$WORK/run.log" \
    || ! find "$P" -path '*/hook-events/done/*.json' | grep -q .; then
    fail "$name: the steps after the merge did not run"; return 1
  fi
  pass "$name"
}

# refused <rc> <name>: the wrapper must have failed and asked for no merge.
refused() {
  local rc="$1" name="$2"
  if [ "$rc" -ne 0 ] && [ ! -s "$STUB/merged" ]; then pass "$name"
  else fail "$name: exit $rc, merge calls: $(cat "$STUB/merged" 2>/dev/null)"; fi
}

echo "=== who is the engine, as installed (layout $LAYOUT) ==="
# The installer rewrites the engine's address to the project's; the list of the
# engine's own repositories must come through unchanged.
is_engine() { in_project bash -c "source '$E/scripts/lib/ci-status-check.sh' && _ci_is_engine_repo '$1'"; }
if is_engine "$SLUG"; then fail "the installed project takes itself for the engine"
else pass "the installed project is not the engine"; fi
if is_engine fulcrumaxe/fulcrumaxe; then pass "the engine's repository is still held to the engine's checks"
else fail "the engine's repository is no longer recognised"; fi

echo "=== the normal merge, nothing set ==="
reset; wrapper; merged_once $? "nothing set: one merge call, then the post-merge steps"
reset; wrapper
merged_once $? "nothing set, second time" && calls_to_merge > "$WORK/baseline.calls"
[ -s "$WORK/baseline.calls" ] || die "no record of the normal merge's gh calls" "$WORK/run.log"

echo "=== counter-checks, nothing set ==="
reset; echo failure > "$STUB/checks"; wrapper; refused $? "red checks: no merge call"
if grep -q -- '--force-no-ci' "$WORK/run.log"; then fail "the refusal recommends --force-no-ci"
else pass "the refusal does not recommend --force-no-ci"; fi
reset; : > "$STUB/labels"; wrapper; refused $? "missing label: no merge call"
reset; echo "$OTHER_SHA" > "$STUB/head"; wrapper; refused $? "a head without a test run: no merge call"
reset; mv "$RECEIPT" "$WORK/receipt.saved"; wrapper; refused $? "missing receipt: no merge call"
mv "$WORK/receipt.saved" "$RECEIPT"

echo "=== a new commit while the wrapper runs ==="
# The new commit has no test run and its checks are green.
newer_commit() {
  local rc="$1" name="$2"
  refused "$rc" "$name: no merge call"
  if ! grep -q 'got a new commit during the check' "$WORK/run.log"; then fail "$name: did not say why"; fi
}
reset; echo actions/variables/CI_DISABLED > "$STUB/push_after"; wrapper
newer_commit $? "a push after the Two-Gate check, before CI is read"
reset; echo /check-runs > "$STUB/push_after"; wrapper
newer_commit $? "a push after CI is read, before the merge"
reset; echo push > "$STUB/answer_409"; wrapper
newer_commit $? "a 409 because of a push: no second attempt on the new commit"
reset; echo same > "$STUB/answer_409"; wrapper
merged_once $? "a 409 with the head unchanged: retried for the same commit"
[ "$(cat "$STUB/answered_409" 2>/dev/null)" = "$MERGE_LINE" ] || fail "the refused attempt was not for the tested commit"

echo "=== a bash without compgen ==="
NOCOMP="BASH_ENV=$WORK/no-compgen.sh"
if "${CLEAN[@]}" "$NOCOMP" bash -c 'compgen -e' >/dev/null 2>&1; then
  fail "the run without compgen still has it"
else
  reset; wrapper "$NOCOMP"; merged_once $? "without compgen: the normal merge"
  reset; echo failure > "$STUB/checks"
  wrapper "$NOCOMP" CI_STATUS_TEST_MODE=1 CI_KILL_SWITCH_OVERRIDE=true
  refused $? "without compgen: red checks and a left-over kill switch: no merge call"
fi

echo "=== one left-over variable per run: the same gh calls as with nothing set ==="
# leftover NAME=value [VAR=value ...]: the run must merge and ask GitHub exactly
# what it asked before.
leftover() {
  local label="${1%%=*}" rc
  reset; wrapper "$@"; rc=$?
  merged_once "$rc" "$label is ignored" || return 0
  if ! calls_to_merge | diff "$WORK/baseline.calls" - > "$WORK/calls.diff"; then
    fail "$label changed what the wrapper asked GitHub: $(head -5 "$WORK/calls.diff")"
  fi
}
leftover CI_STATUS_TEST_MODE=1 CI_KILL_SWITCH_OVERRIDE=true
leftover "CI_STATUS_OVERRIDE_77=[]" CI_STATUS_TEST_MODE=1
leftover "CI_STATUS_HEAD_SHA_77=$OTHER_SHA" CI_STATUS_TEST_MODE=1
leftover CI_PR_FILES_77=.github/workflows/x.yml
leftover CI_PROVENANCE_BLOCKED_4200=yes
leftover CI_KILL_SWITCH_OVERRIDE=true
leftover 'PR_DEP_OPEN_LIST_JSON=[{"number":9,"baseRefName":"add-thing"}]'
leftover PR_DEP_HEADREF_77=other
leftover PR_DEPENDENTS_TEST_MODE=1
leftover PR_PLANE_RESOLVE_OVERRIDE_NAME=code PR_PLANE_RESOLVE_OVERRIDE_REPO=other/elsewhere
leftover CI_MERGE_MODE=echo
leftover "CI_ENGINE_REPOS_EXTRA=$SLUG"
leftover STEP5_TEST_MODE=1
leftover "GATE1_RECEIPT_HEAD_SHA_77=$OTHER_SHA"
leftover 'GATE1_RECEIPT_JSON_77={}'
leftover "GATE1_RECEIPT_STATE_DIR=$WORK/elsewhere"
leftover 'TWO_GATE_PR_BODY_77=nothing here'
# A value with a space and a real line break.
leftover GATE1_RECEIPT_PR_BODY_77=$'not a receipt\nGate 1: N/A'

if [ -s "$WORK/claude-calls" ]; then fail "something started claude"; fi

echo ""
echo "test_merge_real_user: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
