#!/usr/bin/env bash
# scripts/telemetry-erase.sh — erase every row this install ever sent (D#2565).
#
# Reads the install id itself and issues the DELETE — the id never reaches
# scrollback or a clipboard on a machine whose code plane is public.
#
# Ordering matters: run this BEFORE deleting the state file (or the whole
# state dir). Deleting the state file first permanently forfeits erasure of
# rows already sent — the id is gone locally, but the rows persist
# server-side under an id nobody can reproduce anymore. See CLAUDE.md.

set -uo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib/fx-paths.sh" || exit 1
REPO_ROOT="$FX_ENGINE_DIR"

DRY_RUN=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
  esac
done

report() { PYTHONPATH="$REPO_ROOT" python3 "$REPO_ROOT/fx_engine/telemetry_report.py" "$@"; }

# Stop sending first: tomorrow's start must not put back what is erased now.
OFF=true
if [ "$DRY_RUN" = false ]; then
  report --stop || OFF=false
  python3 "$REPO_ROOT/fx_engine/control_plane.py" set gates.telemetry_report false >/dev/null || OFF=false
  [ "$(python3 "$REPO_ROOT/fx_engine/control_plane.py" get gates.telemetry_report 2>/dev/null)" = false ] || OFF=false
  if [ "$OFF" = true ]; then
    echo "Reporting is off."
  else
    echo "Could not turn reporting off; set gates.telemetry_report to false yourself." >&2
  fi
fi

INSTALL_ID="$(PYTHONPATH="$REPO_ROOT" python3 "$REPO_ROOT/fx_engine/telemetry_install_id.py" --read 2>/dev/null)"

if [ -z "$INSTALL_ID" ]; then
  echo "No telemetry install id found for this machine — nothing to erase."
  [ "$OFF" = true ]
  exit
fi

# Never print the literal id — a short, redacted stand-in only. Kept to 2+2
# characters (16 bits) rather than 4+4: enough for an operator to eyeball
# "yes, that's the run I meant", but 4+4 (32 bits) was flagged as usable for
# cross-log correlation even though it can't reproduce the real id.
REDACTED="${INSTALL_ID:0:2}...${INSTALL_ID: -2}"

if [ "$DRY_RUN" = true ]; then
  echo "Would issue: DELETE /api/telemetry  host=fulcrumaxe.dev  install=${REDACTED}"
  exit 0
fi

URL="https://fulcrumaxe.dev/api/telemetry"
PROTO="=https"
# For tests: a server on this machine, and nothing else.
if [ -n "${FX_TELEMETRY_URL:-}" ]; then
  [[ "$FX_TELEMETRY_URL" =~ ^http://127\.0\.0\.1:[0-9]+/[A-Za-z0-9/_-]*$ ]] || { echo "FX_TELEMETRY_URL must be on 127.0.0.1." >&2; exit 2; }
  URL="$FX_TELEMETRY_URL"
  PROTO="=http"
  echo "Used the test address in FX_TELEMETRY_URL, not fulcrumaxe.dev."
fi

# The id goes in on stdin, not on the command line. -q comes first: a .curlrc
# could send it somewhere else. Redirects are not followed.
ANSWER="$(printf '{"install": "%s"}' "$INSTALL_ID" | curl -q -sS --connect-timeout 1 --max-time 1.5 --retry 0 \
  --proto "$PROTO" -A fulcrumaxe \
  --noproxy 127.0.0.1 -X DELETE "$URL" \
  -H "Content-Type: application/json" \
  --data-binary @- \
  -w '\n%{http_code}')"
RC=$?
CODE="${ANSWER##*$'\n'}"

# Erased means status 200 and a body that says so. Nothing else counts.
if [ "$RC" -eq 0 ] && [ "$CODE" = 200 ] && printf '%s' "${ANSWER%$'\n'*}" |
  python3 -I -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("deleted") is True else 1)' 2>/dev/null; then
  report --forget-id || { echo "Erased, but the install id file could not be removed." >&2; exit 1; }
  echo "Erased what was sent (install ${REDACTED}); the id is deleted here too."
  [ "$OFF" = true ]
  exit
fi
echo "Erase failed (curl exit ${RC}, status ${CODE:-none}). The id is kept: run this again."
exit 1
