#!/usr/bin/env bash
# tests/test_gate1_checker.sh — a receipt with a "source" is accepted only when
# the project's own gate1_checker answers for it (docs/project-hooks.md). Runs
# the real gate1_receipt_check in a throwaway repository with a stand-in gh.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SRC/tests/helpers/assert.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/gate1-checker-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
export AUTONOMOUS_TEAM_STATE_DIR="$TMP/state" AUTONOMOUS_TEAM_REPO=acme/app
mkdir -p "$TMP/state" "$TMP/bin"
HEAD_SHA=1111111111111111111111111111111111111111
BASE_SHA=2222222222222222222222222222222222222222
export HEAD_SHA BASE_SHA
cat >"$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"--json state,headRefOid,baseRefName"*) echo "${PR_STATE:-OPEN} ${PR_HEAD:-$HEAD_SHA} main" ;;
  *"commits/heads/main"*) echo "$BASE_SHA" ;;
  *"--json body"*) echo "${BODY:-Gate 1: PASS}" ;;
  *"/pulls/7/files"*) echo "${FILES-F:README.md}" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

W="$TMP/w"
mkdir -p "$W/scripts/local" "$W/.autonomous-team"
cp -R "$SRC/scripts/lib" "$W/scripts/lib"
cp -R "$SRC/fx_engine" "$W/fx_engine"
git -C "$W" init -q -b main
printf '{"repo":"acme/app"}\n' >"$W/.autonomous-team/project.json"
config() { printf '%s\n' "$1" >"$W/.autonomous-team/config.json"; }
ON='{"repo":"acme/app","project_hooks":{"gate1_checker":"scripts/local/check.sh","timeout_seconds":2}}'
# The stand-in checker answers with what it was asked, unless told otherwise.
cat >"$W/scripts/local/check.sh" <<'EOF'
[ -z "${CHECK_SLEEP:-}" ] || sleep "$CHECK_SLEEP"
[ -z "${CHECK_SAY:-}" ] || { echo "$CHECK_SAY"; exit 0; }
printf '{"ok":%s,"repo":"%s","pr":%s,"head_sha":"%s","base_sha":"%s","receipt":"%s"}\n' \
  "${CHECK_OK:-true}" "$1" "$2" "$3" "${CHECK_BASE:-$4}" "$5"
exit "${CHECK_RC:-0}"
EOF

# shellcheck source=scripts/lib/gate1-receipt-check.sh
source "$W/scripts/lib/gate1-receipt-check.sh"
RECEIPT="$(gate1_receipt_path "$(_g1rc_state_dir)" acme/app 7 "$HEAD_SHA")"
mkdir -p "$(dirname "$RECEIPT")"
receipt() { printf '%s\n' "$1" >"$RECEIPT"; }
GOOD="{\"schema\":2,\"source\":\"ci_run\",\"caller\":{\"pr\":7,\"repo\":\"acme/app\",\"pr_head_sha\":\"$HEAD_SHA\"},\"ci_run\":{}}"
# check — RC STATE; OUT holds what was said.
check() {
  RC=0
  gate1_receipt_check 7 acme/app "$HEAD_SHA" 2>"$TMP/err" || RC=$?
  STATE="$RC $GATE1_RECEIPT_CHECK_STATE"
  OUT="$GATE1_RECEIPT_CHECK_REASON $(cat "$TMP/err")"
}

receipt "$GOOD"
config '{"repo":"acme/app"}'
check
_assert_eq "no setting: refused as unknown" "1 malformed" "$STATE"

config "$ON"
check
_assert_eq "checker says ok: accepted ($OUT)" "0 ok" "$STATE"
_assert_contains "names the checker" "checker scripts/local/check.sh" "$OUT"
_assert_contains "keeps it for the audit" "source ci_run" "$GATE1_RECEIPT_CHECK_VOUCHER"

_assert_eq "no notice for other files" "" "$GATE1_RECEIPT_CHECK_NOTICE"
FILES=F:scripts/local/check.sh check
_assert_eq "a changed checker is named" 'this change alters what runs on your computer after the merge: "scripts/local/check.sh"' "$GATE1_RECEIPT_CHECK_NOTICE"
FILES= check
_assert_eq "no file list: said that it was not checked" \
  "what runs on your computer after the merge was not checked (the reason is above)" "$GATE1_RECEIPT_CHECK_NOTICE"

CHECK_OK=false check; _assert_eq "ok false" "1 checker_refused" "$STATE"
CHECK_OK='"true"' check; _assert_eq "ok as text" "1 checker_refused" "$STATE"
CHECK_RC=1 check; _assert_eq "checker fails" "1 checker_refused" "$STATE"
CHECK_BASE=3333333333333333333333333333333333333333 check; _assert_eq "another base" "1 checker_refused" "$STATE"
CHECK_SAY='yes' check; _assert_eq "not the object" "1 checker_refused" "$STATE"
CHECK_SAY='{"ok":true}' check; _assert_eq "values missing" "1 checker_refused" "$STATE"
CHECK_SLEEP=20 check; _assert_eq "time limit" "1 checker_refused" "$STATE"
_assert_eq "no voucher after a refusal" "" "$GATE1_RECEIPT_CHECK_VOUCHER"
PR_STATE=CLOSED check; _assert_eq "closed pull request" "1 checker_refused" "$STATE"
PR_HEAD="$BASE_SHA" check; _assert_eq "head moved" "1 checker_refused" "$STATE"
BODY='Gate 1: N/A — docs' check; _assert_eq "body says N/A" "1 checker_refused" "$STATE"
BODY=$'Gate 1 ran on CI\nGate 2: N/A — docs' check; _assert_eq "another line's N/A is not Gate 1's" "0 ok" "$STATE"
receipt "${GOOD/\"ci_run\":\{\}/\"ci_run\":{\"partial\":true\}}"
check; _assert_eq "partial run" "1 checker_refused" "$STATE"
receipt "${GOOD/\"pr\":7/\"pr\":8}"
check; _assert_eq "another pull request's receipt" "1 checker_refused" "$STATE"

receipt "$GOOD"
config "${ON/check.sh/gone.sh}"
check; _assert_eq "named and missing" "1 checker_refused" "$STATE"
config "${ON/scripts\/local\/check.sh/..\/check.sh}"
check; _assert_eq "outside the project" "1 checker_refused" "$STATE"

# A receipt of the engine's own shape never reaches the checker.
config "$ON"
receipt '{"schema":1,"caller":{},"head_reported":{}}'
CHECK_SAY=never check; _assert_eq "no source: the engine judges it" "1 malformed" "$STATE"

summary
