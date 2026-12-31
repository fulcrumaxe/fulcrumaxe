#!/usr/bin/env bash
# tests/test_gate1_writer_and_check.sh — the real runner and receipt writer
# (gate1-invoke.sh), then the real receipt check on what they wrote, in a
# throwaway repository with a stand-in gh.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SRC/tests/helpers/assert.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/gate1-writer-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
export AUTONOMOUS_TEAM_STATE_DIR="$TMP/state" AUTONOMOUS_TEAM_REPO=acme/app
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
mkdir -p "$TMP/state" "$TMP/bin"

W="$TMP/w"
mkdir -p "$W/tests" "$W/.autonomous-team"
cp -R "$SRC/scripts" "$W/scripts"
cp -R "$SRC/fx_engine" "$W/fx_engine"
printf '{"repo":"acme/app"}\n' >"$W/.autonomous-team/project.json"
printf '{"repo":"acme/app"}\n' >"$W/.autonomous-team/config.json"
printf 'echo fine\n' >"$W/tests/test_new.sh"
git -C "$W" init -q -b main
git -C "$W" add -A
git -C "$W" commit -q -m fixture
SHA="$(git -C "$W" rev-parse HEAD)"
export SHA
# The pull request's tree; the runner that judges it is the project's own copy.
git clone -q "$W" "$TMP/tree"

cat >"$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"--json headRefOid"*) echo "$SHA" ;;
  *"--json baseRefOid"*) echo "$SHA" ;;
  *"--json baseRefName"*) echo main ;;
  *"--json body"*) echo "Gate 1: PASS" ;;
  *"/pulls/7/files"*"removed"*) for f in ${REMOVED:-}; do echo "D:$f" | tr '|' '\t'; done ;;
  *"/pulls/7/files"*) [ -n "${FILES:-}" ] && printf '%s\n' "$FILES" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

# shellcheck source=scripts/lib/gate1-receipt-check.sh
source "$W/scripts/lib/gate1-receipt-check.sh"

# run <changed file...> — RC, STATE, SAID and RECEIPT after writer and check.
run() {
  printf '%s\n' "$@" >"$TMP/changed"
  rm -rf "$TMP/state/gate1-receipts"
  (cd "$W" && bash "$W/scripts/gate1-invoke.sh" --pr 7 --tree "$TMP/tree" --pr-head-sha "$SHA" \
    --changed-files-from "$TMP/changed") >"$TMP/run.log" 2>&1 || { tail -5 "$TMP/run.log"; }
  RECEIPT="$(gate1_receipt_path "$(_g1rc_state_dir)" acme/app 7 "$SHA")"
  RC=0
  gate1_receipt_check 7 acme/app "$SHA" 2>"$TMP/err" || RC=$?
  STATE="$RC $GATE1_RECEIPT_CHECK_STATE"
  SAID="$GATE1_RECEIPT_CHECK_REASON $(cat "$TMP/err")"
}
recorded() { jq -c ".head_reported.measured_tree.$1" "$RECEIPT"; }

run tests/test_new.sh notes.txt
_assert_eq "an uncovered file beside a tested one: accepted ($SAID)" "0 ok" "$STATE"
_assert_eq "and recorded" '["notes.txt"]' "$(recorded no_test_covers)"
_assert_eq "no line about what runs" "" "$GATE1_RECEIPT_CHECK_NOTICE"

run tests/test_new.sh .autonomous-team/config.json
_assert_eq "the config needs its own cover" "1" "$RC"
_assert_contains "for that reason, not the receipt's shape" ".autonomous-team/config.json" "$SAID"
_assert_eq "and it is recorded" '[".autonomous-team/config.json"]' "$(recorded alters_what_runs)"
_assert_eq "and said" 'this change alters what runs on your computer after the merge: ".autonomous-team/config.json"' \
  "$GATE1_RECEIPT_CHECK_NOTICE"

REMOVED=tests/test_old.sh run tests/test_new.sh tests/test_old.sh
_assert_eq "a renamed test script passes ($SAID)" "0 ok" "$STATE"
_assert_eq "the old name is listed" '["tests/test_old.sh"]' "$(recorded no_test_covers)"
_assert_eq "and said as removed" 'this change removes tests: "tests/test_old.sh"' "$GATE1_RECEIPT_CHECK_NOTICE"

REMOVED="a/x_test.go web/y.spec.ts web/__tests__/z.js spec/m.rb src/a.py tests/fixtures/f.py test/r.md" \
  run tests/test_new.sh
_assert_eq "test names of other languages, and nothing else" \
  'this change removes tests: "a/x_test.go", "web/y.spec.ts", "web/__tests__/z.js", "spec/m.rb"' \
  "$GATE1_RECEIPT_CHECK_NOTICE"
rm -rf "$TMP/state/gate1-receipts"
REMOVED="test_a.py|test_b.py test_off.py|off.py" run tests/test_new.sh
_assert_eq "a test renamed to another test's name is not removed" 'this change removes tests: "test_off.py"' \
  "$GATE1_RECEIPT_CHECK_NOTICE"
rm -rf "$TMP/state/gate1-receipts"
REMOVED="tests/test_a.sh|tests/test_a.sh.off tests/test_b.py|tests/b_off.py tests/lib/h.sh|tests/lib/i.sh" run tests/test_new.sh
_assert_eq "renamed to a name no runner collects, a test is named" \
  'this change removes tests: "tests/test_a.sh", "tests/test_b.py"' "$GATE1_RECEIPT_CHECK_NOTICE"
rm -rf "$TMP/state/gate1-receipts"
REMOVED=test_gone.py gate1_receipt_check 7 acme/app "$SHA" 2>/dev/null || true
_assert_contains "without a receipt they are named too" 'this change removes tests: "test_gone.py"' \
  "$GATE1_RECEIPT_CHECK_NOTICE"

# Without a receipt (the forced merge asks too) the pull request names the files.
rm -rf "$TMP/state/gate1-receipts"
absent() { gate1_receipt_check 7 acme/app "$SHA" 2>"$TMP/err" || true; }
FILES=$'F:.autonomous-team/config.json\nF:a.txt' absent
_assert_eq "no receipt: still said" 'this change alters what runs on your computer after the merge: ".autonomous-team/config.json"' \
  "$GATE1_RECEIPT_CHECK_NOTICE"
absent
_assert_eq "no receipt, no file list: said that it was not checked" \
  "what runs on your computer after the merge was not checked (the reason is above)" "$GATE1_RECEIPT_CHECK_NOTICE"

summary
