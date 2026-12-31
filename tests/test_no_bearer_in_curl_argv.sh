#!/usr/bin/env bash
# tests/test_no_bearer_in_curl_argv.sh -- keep bearer tokens and API keys off command lines (CWE-214).
#
# A value in a curl argument shows in the process list, where other users on the machine can read it. These scripts
# pass the bearer to curl as a config on standard input (`curl -K -`) instead. Two parts:
#   1. A scan: no logical line (backslash continuations joined) of the guarded scripts may hold a -H / --header
#      argument that carries `Authorization: Bearer`. The scanner proves itself on a planted -H line first.
#   2. Behaviour: with a stub curl first on PATH, the real scripts run; the token must be on the stub's stdin and
#      in none of its arguments, and --auth-key must be refused without echoing its value.
#
# SCRIPTS_DIR (default: this repo's scripts/) lets the mutation check point the test at a mutated copy.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=helpers/assert.sh
source "$REPO_ROOT/tests/helpers/assert.sh"
SCRIPTS_DIR="${SCRIPTS_DIR:-$REPO_ROOT/scripts}"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/bearer-argv-$$-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

GUARDED=(a2a-checkin.sh a2a-ask.sh a2a-status.sh api-integration-test.sh run-checklist.sh)

# Prints each offending logical line of $1, if any.
scan() {
  awk '
    { line = (cont ? line " " : "") $0 }
    /\\[[:space:]]*$/ { sub(/\\[[:space:]]*$/, "", line); cont = 1; next }
    { cont = 0 }
    { if (line ~ /(-H|--header)[ =]+.?Authorization:[[:space:]]*Bearer/) print FILENAME ": " line; line = "" }
  ' "$1"
}

# ---- part 1: the scan, with a planted line to prove the scanner can fail
planted="$TMP/planted.sh"
printf 'curl -sf \\\n  -H "Authorization: Bearer $TOKEN" \\\n  "$URL"\n' > "$planted"
_assert_contains "scanner catches a continued -H line" "Authorization: Bearer" "$(scan "$planted")"
printf 'curl_args+=(-H "Authorization: Bearer $KEY")\n' > "$planted"
_assert_contains "scanner catches an array -H element" "Authorization: Bearer" "$(scan "$planted")"
printf 'echo "-H Authorization: Bearer $KEY"\n' > "$planted"
_assert_contains "scanner catches an echoed -H string" "Authorization: Bearer" "$(scan "$planted")"
printf 'printf %%s "header = \\"Authorization: Bearer %%s\\"" "$T" | curl -K - "$U"\n' > "$planted"
_assert_eq "scanner leaves the stdin-config form alone" "" "$(scan "$planted")"

for f in "${GUARDED[@]}"; do
  [[ -f "$SCRIPTS_DIR/$f" ]] || { _fail "$f exists in $SCRIPTS_DIR"; continue; }
  _assert_eq "$f has no Authorization: Bearer in a -H argument" "" "$(scan "$SCRIPTS_DIR/$f")"
  _assert_contains "$f reads the bearer through curl -K -" "-K -" "$(cat "$SCRIPTS_DIR/$f")"
done

# ---- part 2: behaviour with a stub curl
BIN="$TMP/bin"; mkdir -p "$BIN"
cat > "$BIN/curl" <<'EOF'
#!/usr/bin/env bash
{ printf 'ARGV:'; printf ' [%s]' "$@"; printf '\n'; } >> "$STUB_LOG"
if [[ " $* " == *" -K - "* ]]; then { printf 'STDIN:'; cat; printf '\n'; } >> "$STUB_LOG"; fi
# Write the status the scripts read with -w.
printf '000'
exit 0
EOF
chmod +x "$BIN/curl"
export STUB_LOG="$TMP/stub.log"
TOKEN_VALUE="tok-$(printf "%s%s" "$$" "$(date +%s%N)" | sha256sum | cut -c1-20)"

run_stubbed() { # script args...; the environment carries the token
  : > "$STUB_LOG"
  PATH="$BIN:$PATH" A2A_TOKEN="$TOKEN_VALUE" A2A_PORT=1 FX_API_AUTH_KEY="$TOKEN_VALUE" CLAUDE_AGENT_EVENT_ID=agent-x \
    bash "$SCRIPTS_DIR/$1" "${@:2}" > "$TMP/out.txt" 2> "$TMP/err.txt" < /dev/null || true
}
argv_of() { grep '^ARGV:' "$STUB_LOG" || true; }
stdin_of() { grep '^STDIN:' "$STUB_LOG" || true; }

run_stubbed a2a-checkin.sh
_assert_contains "checkin: curl was called" "ARGV:" "$(cat "$STUB_LOG")"
_assert_not_contains "checkin: token not in curl argv" "$TOKEN_VALUE" "$(argv_of)"
_assert_not_contains "checkin: no -H in curl argv" "[-H]" "$(argv_of)"
_assert_contains "checkin: token on curl stdin as a config header" "header = \"Authorization: Bearer $TOKEN_VALUE\"" "$(stdin_of)"

run_stubbed a2a-status.sh --to other "a status line"
_assert_contains "status: curl was called" "ARGV:" "$(cat "$STUB_LOG")"
_assert_not_contains "status: token not in curl argv" "$TOKEN_VALUE" "$(argv_of)"
_assert_contains "status: token on curl stdin" "Authorization: Bearer $TOKEN_VALUE" "$(stdin_of)"

run_stubbed a2a-ask.sh --to other --timeout 1 "a question"
_assert_contains "ask: curl was called" "ARGV:" "$(cat "$STUB_LOG")"
_assert_not_contains "ask: token not in curl argv" "$TOKEN_VALUE" "$(argv_of)"
_assert_contains "ask: token on curl stdin" "Authorization: Bearer $TOKEN_VALUE" "$(stdin_of)"

# --auth-key is refused, the value is never echoed, and nothing is sent.
for s in api-integration-test.sh run-checklist.sh; do
  for form in "--auth-key $TOKEN_VALUE" "--auth-key=$TOKEN_VALUE"; do
    : > "$STUB_LOG"
    rc=0
    # shellcheck disable=SC2086
    PATH="$BIN:$PATH" bash "$SCRIPTS_DIR/$s" $form --no-start > "$TMP/out.txt" 2> "$TMP/err.txt" < /dev/null || rc=$?
    [[ "$rc" -ne 0 ]] && PASS=$((PASS + 1)) || _fail "$s refuses '${form%% *}' with a non-zero exit"
    _assert_contains "$s names FX_API_AUTH_KEY in its refusal" "FX_API_AUTH_KEY" "$(cat "$TMP/err.txt")"
    _assert_not_contains "$s does not echo the key (stderr)" "$TOKEN_VALUE" "$(cat "$TMP/err.txt")"
    _assert_not_contains "$s does not echo the key (stdout)" "$TOKEN_VALUE" "$(cat "$TMP/out.txt")"
    _assert_eq "$s sends nothing after refusing" "" "$(cat "$STUB_LOG")"
  done
done

# api-integration-test with the key in the environment: curl sees it on stdin only.
: > "$STUB_LOG"
PATH="$BIN:$PATH" FX_API_AUTH_KEY="$TOKEN_VALUE" bash "$SCRIPTS_DIR/api-integration-test.sh" --no-start > "$TMP/out.txt" 2> "$TMP/err.txt" < /dev/null || true
_assert_contains "integration test: curl was called" "ARGV:" "$(cat "$STUB_LOG")"
_assert_not_contains "integration test: key not in any curl argv" "$TOKEN_VALUE" "$(argv_of)"
_assert_contains "integration test: key on curl stdin" "Authorization: Bearer $TOKEN_VALUE" "$(stdin_of)"
_assert_not_contains "integration test: key not printed" "$TOKEN_VALUE" "$(cat "$TMP/out.txt")"

# ---- hostile tokens: the exact escaped config line must reach curl's stdin, and only one header line
check_hostile() { # label script env-var token expected-config-line args...
  local label="$1" script="$2" var="$3" tok="$4" want="$5"
  shift 5
  : > "$STUB_LOG"
  env "PATH=$BIN:$PATH" "$var=$tok" A2A_PORT=1 CLAUDE_AGENT_EVENT_ID=agent-x \
    bash "$SCRIPTS_DIR/$script" "$@" > "$TMP/out.txt" 2> "$TMP/err.txt" < /dev/null || true
  # The integration test also sends an empty config and a deliberate wrong key; the only config carrying the token is compared.
  local seen
  seen="$(stdin_of | grep -v -e '^STDIN:$' -e 'Bearer wrongkey' | sort -u)"
  _assert_eq "$label: exact config line on stdin" "STDIN:$want" "$seen"
  _assert_eq "$label: no stray config lines" "" "$(grep -v -e '^ARGV:' -e '^STDIN:' -e '^$' "$STUB_LOG" || true)"
}
HOSTILE_TOKENS=('a"b' 'abc\' 'abc" -o "/x' 'x"; header = "X-Evil: 1')
HOSTILE_WANT=('header = "Authorization: Bearer a\"b"'
  'header = "Authorization: Bearer abc\\"'
  'header = "Authorization: Bearer abc\" -o \"/x"'
  'header = "Authorization: Bearer x\"; header = \"X-Evil: 1"')
for i in "${!HOSTILE_TOKENS[@]}"; do
  check_hostile "checkin hostile #$i" a2a-checkin.sh A2A_TOKEN "${HOSTILE_TOKENS[$i]}" "${HOSTILE_WANT[$i]}"
  check_hostile "status hostile #$i" a2a-status.sh A2A_TOKEN "${HOSTILE_TOKENS[$i]}" "${HOSTILE_WANT[$i]}" --to other "a status line"
  check_hostile "ask hostile #$i" a2a-ask.sh A2A_TOKEN "${HOSTILE_TOKENS[$i]}" "${HOSTILE_WANT[$i]}" --to other --timeout 1 "a question"
  check_hostile "integration hostile #$i" api-integration-test.sh FX_API_AUTH_KEY "${HOSTILE_TOKENS[$i]}" "${HOSTILE_WANT[$i]}" --no-start
done

# ---- a line break in the token is refused before curl runs: non-zero exit, one stderr line without the value
for s in a2a-checkin.sh a2a-status.sh a2a-ask.sh api-integration-test.sh run-checklist.sh; do
  for tok in $'ab\ncd' $'ab\rcd'; do
    : > "$STUB_LOG"
    rc=0
    env "PATH=$BIN:$PATH" A2A_TOKEN="$tok" FX_API_AUTH_KEY="$tok" A2A_PORT=1 \
      bash "$SCRIPTS_DIR/$s" --no-start > "$TMP/out.txt" 2> "$TMP/err.txt" < /dev/null || rc=$?
    [[ "$rc" -ne 0 ]] && PASS=$((PASS + 1)) || _fail "$s exits non-zero for a token with a line break"
    _assert_eq "$s: one stderr line" "1" "$(wc -l < "$TMP/err.txt" | tr -d ' ')"
    _assert_not_contains "$s: stderr omits the value" "ab" "$(cat "$TMP/err.txt")"
    _assert_eq "$s: curl never ran" "" "$(cat "$STUB_LOG")"
  done
done

summary
