#!/usr/bin/env bash
# scripts/lib/telemetry.sh — opt-in daily counter report to fulcrumaxe.dev (D#2565).
#
# The gate check is the FIRST statement. Nothing below it resolves a
# hostname, opens a socket, or shells out to curl before that check passes
# — a DNS lookup ahead of the gate is itself a leak (it tells a resolver
# this host runs the tool, before a byte of payload exists).
#
# With the gate on, fx_engine/telemetry_report.py decides whether a report is
# due (a person agreed on this install, not yet tried today, something to
# report) and prints the report; the disclosure is shown at opt-in, where the
# person is asked. This file sends it and hands the answer back. A server that cannot be reached is silent, and nothing
# here can fail the ritual that calls it.
#
# Called from the end of scripts/start-the-day.sh, after the sweeps.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

GATE="$(python3 "$REPO_ROOT/fx_engine/control_plane.py" get gates.telemetry_report 2>/dev/null)"
if [ "$GATE" != "true" ]; then
  # Switched off, by hand too: an earlier yes no longer counts. Local only.
  if [ "$GATE" = "false" ]; then
    PYTHONPATH="$REPO_ROOT" python3 -W ignore "$REPO_ROOT/fx_engine/telemetry_report.py" --switched-off >/dev/null 2>&1 || true
  fi
  exit 0
fi

URL="https://fulcrumaxe.dev/api/telemetry"
PROTO="=https"
# For tests: a server on this machine, and nothing else.
if [ -n "${FX_TELEMETRY_URL:-}" ]; then
  [[ "$FX_TELEMETRY_URL" =~ ^http://127\.0\.0\.1:[0-9]+/[A-Za-z0-9/_-]*$ ]] || exit 0
  URL="$FX_TELEMETRY_URL"
  PROTO="=http"
fi

# stderr is for the "nobody has agreed" line; a crash leaves REPORT empty.
REPORT="$(PYTHONPATH="$REPO_ROOT" python3 -W ignore "$REPO_ROOT/fx_engine/telemetry_report.py" --prepare)" || exit 0
[ -n "$REPORT" ] || exit 0

# The report goes in on stdin, so the install id is not on a command line.
# -q comes first: a .curlrc could send a copy of it somewhere else.
ANSWER="$(printf '%s' "$REPORT" | curl -q -s --connect-timeout 1 --max-time 1.5 --retry 0 \
  --proto "$PROTO" -A fulcrumaxe \
  --noproxy 127.0.0.1 -H "Content-Type: application/json" --data-binary @- \
  -w '\n%{http_code}' "$URL" 2>/dev/null)" || true
CODE="${ANSWER##*$'\n'}"
printf '%s' "${ANSWER%$'\n'*}" |
  PYTHONPATH="$REPO_ROOT" python3 -W ignore "$REPO_ROOT/fx_engine/telemetry_report.py" --record "${CODE:-0}" || true
exit 0
