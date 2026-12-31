#!/usr/bin/env bash
# scripts/lib/selfheal-dial.sh — may the start of the day install the sandbox
# hook on its own?
#
# selfheal_sandbox_install_ok <project config.json> <engine root>
#
# Returns 0 (install) unless the project sets gates.sandbox_install_asks_dial to
# exactly true. With it set, 0 only when the sandbox.modify dial is at 'act';
# a dial check that cannot run is a no.
selfheal_sandbox_install_ok() {
  python3 -I -c 'import json, sys
try:
    asks = json.load(open(sys.argv[1]))["gates"]["sandbox_install_asks_dial"] is True
except Exception:
    asks = False
if not asks:
    sys.exit(0)
sys.path.insert(0, sys.argv[2])
try:
    from fx_engine.dial_registry import check
    allowed = check("sandbox.modify", 5)[0] is True
except Exception:
    allowed = False
sys.exit(0 if allowed else 3)' "$1" "$2" >/dev/null 2>&1
}
