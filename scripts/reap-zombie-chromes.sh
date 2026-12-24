#!/usr/bin/env bash
# Kill chrome processes started by puppeteer (gitignored profile dirs) that
# aren't part of today's MCP supervisor tree.
#
# Puppeteer creates a temp profile dir matching 'puppeteer_dev_chrome_profile'.
# The chrome-devtools-mcp supervisor does NOT use this profile path, so this
# pattern is safe to target. Only browsers started inside this project are
# killed: another project's test browsers have the same name.
#
# Usage:
#   bash scripts/reap-zombie-chromes.sh
# Exit: always 0 (non-fatal — zombie reaping is best-effort).

LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
source "$LIB/project-root.sh" && source "$LIB/own-process.sh" || exit 0

for pid in $(pgrep -f 'puppeteer_dev_chrome_profile' 2>/dev/null); do
  if fx_process_is_ours "$pid"; then
    kill -9 "$pid" 2>/dev/null || true
  fi
done
echo "reaped puppeteer chromes"
