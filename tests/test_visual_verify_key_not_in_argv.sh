#!/usr/bin/env bash
# visual-verify.sh must not put ANTHROPIC_API_KEY on a command line (the process
# list shows it). The session gets it from the environment of a tmux server that
# the script starts itself. tmux and jq are stand-ins: no real session is made.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAIL=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1: want '$3' got '$2'"; FAIL=1; fi; }

mkdir -p "$TMP/bin"
cat > "$TMP/bin/tmux" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_DIR/argv"
case " $* " in *" new-session "*) printf '%s' "${ANTHROPIC_API_KEY:-}" > "$STUB_DIR/session-env"; exit 1 ;; esac
exit 0
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/jq"
chmod +x "$TMP/bin/tmux" "$TMP/bin/jq"

# The checkpoint file only has to exist: the run stops at new-session.
: > "$TMP/checkpoints.json"

KEY="test-$(printf 'not-a-real-key')"
STUB_DIR="$TMP" ANTHROPIC_API_KEY="$KEY" PATH="$TMP/bin:$PATH" VERIFY_OUT_DIR="$TMP/shots" \
  CHECKPOINTS_FILE="$TMP/checkpoints.json" bash "$ROOT/scripts/visual-verify.sh" true > "$TMP/out" 2>&1

check "the session is started" "$(grep -c 'new-session' "$TMP/argv" 2>/dev/null)" 1
check "the key is on no tmux command line" "$(grep -cF "$KEY" "$TMP/argv" 2>/dev/null)" 0
check "the session inherits the key" "$(cat "$TMP/session-env" 2>/dev/null)" "$KEY"
check "every call uses the run's own server" "$(grep -vc '^-L fx-visual-verify-' "$TMP/argv" 2>/dev/null)" 0

exit "$FAIL"
